-- Run the Lua stdlib test suite and validate trace JSON.
--
--   LUA=/path/to/lua5.4 lua tests/stdlib/run.lua
--
-- The runner is plain Lua 5.4 so the stdlib job never needs Python.  It runs
-- every tests/stdlib/test_*.lua, then the trace schema, trace-env and
-- main.lua entry checks from the old runner.

local is_windows = package.config:sub(1, 1) == "\\"

local function native(path)
  if is_windows then
    return (path:gsub("/", "\\"))
  end
  return path
end

local function quote(text)
  if text:find(" ", 1, true) then
    return '"' .. text .. '"'
  end
  return text
end

local function resolve_exe(path)
  local handle = io.open(path, "rb")
  if handle then
    handle:close()
    return path
  end
  handle = io.open(path .. ".exe", "rb")
  if handle then
    handle:close()
    return path .. ".exe"
  end
  return path
end

-- Some hosts have no subprocesses: io.popen is missing outright in the C
-- interpreter and refuses at call time in others, so every use is pcall'd.
local function popen(command)
  if not io.popen then return nil end
  local ok, handle = pcall(io.popen, command)
  if not ok or not handle then return nil end
  return handle
end

local function current_dir()
  local handle = popen(is_windows and "cd" or "pwd")
  if handle then
    local dir = handle:read("*l")
    handle:close()
    if dir then
      dir = dir:gsub("\r$", "")
      if dir ~= "" then return dir end
    end
  end
  return (os.getenv("PWD") or "."):gsub("[/\\]+$", "")
end

local function temp_dir()
  local dir = os.getenv("TMPDIR") or os.getenv("TEMP") or os.getenv("TMP") or "/tmp"
  return (dir:gsub("[/\\]+$", ""))
end

local counter = 0
local process_token = (tostring({}):match("(%x+)$") or "0") .. "-" .. tostring(os.time()) .. "-" .. tostring(math.random(0, 0x7fffffff))
local function temp_path(suffix)
  counter = counter + 1
  local dir = temp_dir()
  local sep = dir:find("\\", 1, true) and "\\" or "/"
  return dir .. sep .. "s2l-stdlib-" .. process_token .. "-" .. tostring(counter) .. (suffix or ".tmp")
end

local function read_file(path)
  local handle = io.open(path, "rb")
  if not handle then return nil end
  local data = handle:read("*a") or ""
  handle:close()
  return (data:gsub("\r\n", "\n"))
end

local function env_prefix(env)
  local parts = {}
  if is_windows then
    for key, value in pairs(env) do
      parts[#parts + 1] = 'set "' .. key .. '=' .. value .. '"'
    end
    if #parts == 0 then return "" end
    return table.concat(parts, " && ") .. " && "
  end
  for key, value in pairs(env) do
    parts[#parts + 1] = key .. '="' .. value .. '"'
  end
  if #parts == 0 then return "" end
  return table.concat(parts, " ") .. " "
end

local function run(exe, script, extra_env, cwd)
  local out_path = temp_path(".out")
  local err_path = temp_path(".err")
  local env = {
    LUA_PATH = "stdlib/?.lua;stdlib/?/init.lua;tests/stdlib/?.lua;;",
  }
  for key, value in pairs(extra_env or {}) do env[key] = value end
  local command = env_prefix(env) .. quote(native(exe)) .. " " .. quote(native(script)) ..
    " > " .. quote(out_path) .. " 2> " .. quote(err_path)
  if cwd then
    if is_windows then
      command = 'cd /d "' .. native(cwd) .. '" && ' .. command
    else
      command = 'cd "' .. cwd .. '" && ' .. command
    end
  end
  local ok, _, code = os.execute(command)
  local stdout = read_file(out_path)
  local stderr = read_file(err_path)
  os.remove(out_path)
  os.remove(err_path)
  if ok == true then
    code = 0
  elseif type(code) ~= "number" then
    code = 1
  end
  return code, stdout or "", stderr or ""
end

-- -- minimal JSON decoder ----------------------------------------------------

local function json_decode(text)
  local pos = 1
  local function skip()
    while text:sub(pos, pos):match("%s") do pos = pos + 1 end
  end
  local parse_value
  local function parse_string()
    pos = pos + 1
    local out = {}
    while true do
      local c = text:sub(pos, pos)
      if c == '"' then
        pos = pos + 1
        break
      elseif c == "\\" then
        local esc = text:sub(pos + 1, pos + 1)
        local map = { ['"'] = '"', ["\\"] = "\\", ["/"] = "/",
                      b = "\b", f = "\f", n = "\n", r = "\r", t = "\t" }
        if esc == "u" then
          local hex = text:sub(pos + 2, pos + 5)
          out[#out + 1] = utf8.char(tonumber(hex, 16))
          pos = pos + 6
        else
          out[#out + 1] = map[esc] or esc
          pos = pos + 2
        end
      else
        out[#out + 1] = c
        pos = pos + 1
      end
    end
    return table.concat(out)
  end
  local function parse_number()
    local start = pos
    while text:sub(pos, pos):match("[-+0-9.eE]") do pos = pos + 1 end
    return tonumber(text:sub(start, pos - 1))
  end
  parse_value = function()
    skip()
    local c = text:sub(pos, pos)
    if c == "{" then
      pos = pos + 1
      local obj = {}
      skip()
      if text:sub(pos, pos) == "}" then pos = pos + 1; return obj end
      while true do
        skip()
        local key = parse_string()
        skip()
        assert(text:sub(pos, pos) == ":", "expected ':'")
        pos = pos + 1
        obj[key] = parse_value()
        skip()
        local sep = text:sub(pos, pos)
        pos = pos + 1
        if sep == "}" then break end
        assert(sep == ",", "expected ',' or '}'")
      end
      return obj
    elseif c == "[" then
      pos = pos + 1
      local arr = {}
      skip()
      if text:sub(pos, pos) == "]" then pos = pos + 1; return arr end
      while true do
        arr[#arr + 1] = parse_value()
        skip()
        local sep = text:sub(pos, pos)
        pos = pos + 1
        if sep == "]" then break end
        assert(sep == ",", "expected ',' or ']'")
      end
      return arr
    elseif c == '"' then
      return parse_string()
    elseif text:sub(pos, pos + 3) == "true" then
      pos = pos + 4
      return true
    elseif text:sub(pos, pos + 4) == "false" then
      pos = pos + 5
      return false
    elseif text:sub(pos, pos + 3) == "null" then
      pos = pos + 4
      return nil
    end
    return parse_number()
  end
  return parse_value()
end

local function decode_lines(text)
  local rows = {}
  for line in text:gmatch("[^\n]+") do
    if line:match("%S") then
      rows[#rows + 1] = json_decode(line)
    end
  end
  return rows
end

-- -- checks -----------------------------------------------------------------

local function check_trace_json(lua)
  local code, stdout, stderr = run(lua, "tests/stdlib/trace_dump.lua")
  if code ~= 0 then
    return false, "trace_dump failed:\n" .. stderr
  end
  local lines = {}
  for line in stdout:gmatch("[^\n]+") do
    if line:match("%S") then lines[#lines + 1] = line end
  end
  if #lines ~= 2 then
    return false, "expected 2 trace lines, got " .. #lines
  end
  local traces = {}
  for index, line in ipairs(lines) do
    local ok, value = pcall(json_decode, line)
    if not ok then
      return false, "invalid JSON on line " .. index .. ": " .. tostring(value)
    end
    traces[index] = value
  end
  for index, trace in ipairs(traces) do
    if trace.frame ~= index - 1 then
      return false, "line " .. (index - 1) .. " frame is " .. tostring(trace.frame)
    end
    for _, key in ipairs({ "frame", "targets", "timer", "answer", "mouse", "clones", "pen" }) do
      if trace[key] == nil then
        return false, "trace line " .. (index - 1) .. " missing " .. key
      end
    end
    if trace.clones ~= 1 then
      return false, "expected one clone, got " .. tostring(trace.clones)
    end
    -- The pen array is a per-frame delta like the reference capture: the
    -- segment lands in the frame that drew it and the next frame's array is
    -- empty.
    if type(trace.pen) ~= "table" then
      return false, "pen must be an array"
    end
    if index == 1 then
      if #trace.pen ~= 1 then
        return false, "expected one pen segment"
      end
      local segment = trace.pen[1]
      for _, key in ipairs({ "x1", "y1", "x2", "y2", "color", "size" }) do
        if segment[key] == nil then
          return false, "pen segment missing " .. key
        end
      end
      if segment.color ~= 255 then
        return false, "default pen color should be blue (255), got " .. tostring(segment.color)
      end
    elseif #trace.pen ~= 0 then
      return false, "frame 1 should carry no pen ops, got " .. tostring(#trace.pen)
    end
    local targets = trace.targets
    if type(targets) ~= "table" or #targets ~= 3 then
      return false, "expected 3 targets"
    end
    local stage, sprite, clone = targets[1], targets[2], targets[3]
    if stage.name ~= "Stage" or stage.clone ~= false then
      return false, "bad stage target"
    end
    if stage.say ~= nil then
      return false, "stage say must be null"
    end
    if stage.variables.score ~= 5 or stage.variables.flag ~= true then
      return false, "stage variables: " .. tostring(stage.variables.score)
    end
    if stage.lists.items[1] ~= "a" or stage.lists.items[2] ~= 1 then
      return false, "stage lists"
    end
    if sprite.name ~= "Sprite1" or sprite.clone ~= false then
      return false, "bad sprite target"
    end
    if sprite.say ~= 'he said "hi"\nnext' then
      return false, "sprite say: " .. tostring(sprite.say)
    end
    if sprite.effects.ghost ~= 20 then
      return false, "sprite effects"
    end
    if sprite.pen_down ~= true then
      return false, "sprite pen_down should be true"
    end
    if clone.clone ~= true or clone.name ~= "Sprite1" then
      return false, "bad clone target"
    end
    for _, target in ipairs(targets) do
      for _, key in ipairs({ "name", "clone", "x", "y", "direction", "size",
                             "visible", "costume", "variables", "lists" }) do
        if target[key] == nil then
          return false, "target " .. tostring(target.name) .. " missing " .. key
        end
      end
      if type(target.variables) ~= "table" or type(target.lists) ~= "table" then
        return false, "variables/lists must be objects"
      end
    end
    local mouse = trace.mouse
    if mouse.x == nil or mouse.y == nil or mouse.down == nil then
      return false, "mouse keys"
    end
    if math.abs(trace.timer - (index - 1) / 30) > 1e-9 then
      return false, "timer: " .. tostring(trace.timer)
    end
  end
  if stdout:find('": ', 1, true) then
    return false, "trace JSON is not compact"
  end
  return true, "2 frame lines, schema and types valid"
end

local function check_trace_env(lua)
  local cases = {
    { "default", {}, true, true, false },
    { "lists off", { S2L_TRACE_LISTS = "0" }, false, true, false },
    { "pen count off", { S2L_TRACE_PEN = "0" }, true, false, false },
    { "pen full", { S2L_TRACE_PEN = "full" }, true, true, true },
  }
  for _, case in ipairs(cases) do
    local label, extra, want_lists, want_count, want_pen = case[1], case[2], case[3], case[4], case[5]
    local code, stdout, stderr = run(lua, "tests/stdlib/trace_env_dump.lua", extra)
    if code ~= 0 then
      return false, label .. ": " .. stderr
    end
    local lines = {}
    for line in stdout:gmatch("[^\n]+") do
      if line:match("%S") then lines[#lines + 1] = line end
    end
    if #lines ~= 1 then
      return false, label .. ": expected one line"
    end
    local trace = json_decode(lines[1])
    local stage = trace.targets[1]
    local has_lists = type(stage.lists) == "table" and stage.lists.items ~= nil
    local has_count = trace.pen_count ~= nil and trace.pen_hash ~= nil
    local has_pen = type(trace.pen) == "table" and #trace.pen == 1
    if has_lists ~= want_lists or has_count ~= want_count or has_pen ~= want_pen then
      return false, string.format("%s: lists=%s pen_count=%s pen=%s",
        label, tostring(has_lists), tostring(has_count), tostring(has_pen))
    end
  end
  return true, "lists/pen env switches honored"
end

local MAIN_LUA = [[local base = (arg and arg[0] or "main.lua"):match("^(.*[/\\])") or ""
package.path = base .. "stdlib/?.lua;" .. base .. "?.lua;" .. package.path
local scratch = require("scratch")
local project = require("project")

local frames = tonumber(os.getenv("S2L_FRAMES") or "")
local seed = tonumber(os.getenv("S2L_SEED") or "")
local trace = os.getenv("S2L_TRACE") == "1"
if frames or trace then
  scratch.run(project, { frames = frames, seed = seed, trace = trace })
else
  scratch.run(project)
end
]]

local PROJECT_LUA = [[local scratch = require("scratch")
return scratch.project{
  sprites = {
    {
      name = "Sprite1",
      costumes = { { name = "costume1", asset = "" } },
      variables = { n = 0 },
      scripts = {
        scratch.when_green_flag(function(self)
          while true do
            self.vars.n = self.vars.n + 1
            scratch.yield()
          end
        end),
      },
    },
  },
}
]]

local function check_main_entry(lua)
  local dir = temp_path("")
  os.execute((is_windows and 'mkdir "' or 'mkdir -p "') .. native(dir) .. '"')
  local main_path = dir .. "/main.lua"
  local project_path = dir .. "/project.lua"
  local handle = io.open(main_path, "wb")
  handle:write(MAIN_LUA)
  handle:close()
  handle = io.open(project_path, "wb")
  handle:write(PROJECT_LUA)
  handle:close()
  local root = current_dir()
  local lua_path = root .. "/stdlib/?.lua;" .. root .. "/stdlib/?/init.lua;;"
  local code, stdout, stderr = run(lua, "main.lua", {
    LUA_PATH = lua_path,
    S2L_FRAMES = "2",
    S2L_TRACE = "1",
  }, dir)
  os.remove(main_path)
  os.remove(project_path)
  os.execute((is_windows and 'rmdir "' or 'rm -rf "') .. native(dir) .. '"')
  if code ~= 0 then
    return false, "main.lua failed:\n" .. stderr
  end
  local lines = {}
  for line in stdout:gmatch("[^\n]+") do
    if line:match("%S") then lines[#lines + 1] = line end
  end
  if #lines ~= 2 then
    return false, "main.lua emitted " .. #lines .. " trace lines"
  end
  local traces = {}
  for index, line in ipairs(lines) do
    local ok, value = pcall(json_decode, line)
    if not ok then
      return false, "main.lua trace is not JSON: " .. tostring(value)
    end
    traces[index] = value
  end
  if traces[1].frame ~= 0 or traces[2].frame ~= 1 then
    return false, "main.lua frames"
  end
  local values = { traces[1].targets[2].variables.n, traces[2].targets[2].variables.n }
  if values[1] ~= 1 or values[2] ~= 2 then
    return false, "main.lua variables: " .. tostring(values[1]) .. "," .. tostring(values[2])
  end
  return true, "S2L_FRAMES/S2L_TRACE main.lua works from its directory"
end

-- -- main -------------------------------------------------------------------

local lua = os.getenv("LUA") or os.getenv("S2L_LUA")
if not lua or lua == "" then
  local home = os.getenv("HOME") or os.getenv("USERPROFILE") or ""
  lua = home .. "/.capy/work/ref/" .. (is_windows and "lua.exe" or "lua")
  local handle = io.open(lua, "rb")
  if not handle then
    lua = "lua"
  else
    handle:close()
  end
end
lua = resolve_exe(lua)

local failures = {}
local tests = {}
-- Test files can be named on the command line, which is how a host without
-- io.popen (the C interpreter, minimal Lua builds) runs the suite.
for _, name in ipairs(arg or {}) do tests[#tests + 1] = name end
if #tests == 0 then
  local handle
  if is_windows then
    handle = popen('dir /b "tests\\stdlib\\test_*.lua"')
  else
    handle = popen("ls tests/stdlib/test_*.lua")
  end
  if not handle then
    print("FAIL cannot list the test files here: pass tests/stdlib/test_*.lua as arguments")
    os.exit(1)
  end
  for line in handle:lines() do
    line = line:gsub("\r$", "")
    if line ~= "" then
      if is_windows and not line:find("[/\\]") then
        line = "tests/stdlib/" .. line
      end
      tests[#tests + 1] = line
    end
  end
  handle:close()
end
table.sort(tests)

print("Lua: " .. lua)
for _, test in ipairs(tests) do
  local code, stdout, stderr = run(lua, test)
  local output = (stdout .. stderr):gsub("%s+$", "")
  if code == 0 then
    print(output ~= "" and output or ("PASS " .. test))
  else
    failures[#failures + 1] = test
    print("FAIL " .. test)
    print(output)
  end
end

local ok, message = check_trace_json(lua)
if ok then
  print("PASS trace JSON (" .. message .. ")")
else
  failures[#failures + 1] = "trace JSON"
  print("FAIL trace JSON: " .. message)
end

ok, message = check_trace_env(lua)
if ok then
  print("PASS trace env (" .. message .. ")")
else
  failures[#failures + 1] = "trace env"
  print("FAIL trace env: " .. message)
end

ok, message = check_main_entry(lua)
if ok then
  print("PASS main.lua entry (" .. message .. ")")
else
  failures[#failures + 1] = "main.lua entry"
  print("FAIL main.lua entry: " .. message)
end

if #failures > 0 then
  print(string.format("\n%d failure(s): %s", #failures, table.concat(failures, ", ")))
  os.exit(1)
end
print(string.format("\nAll %d Lua tests and the trace JSON check passed.", #tests))
