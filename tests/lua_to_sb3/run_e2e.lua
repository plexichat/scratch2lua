-- End-to-end forward-direction test: compile a hand-written native-Lua
-- project with `s2l compile`, run the .sb3 in scratch-vm, run the same Lua
-- project directly under the stdlib runtime, and compare their traces frame
-- for frame.
--
--   lua tests/lua_to_sb3/run_e2e.lua [--project FILE] [--inputs FILE]
--       [--frames N] [--seed S] [--fields required|all]
--       [--lua PATH] [--node PATH] [--s2l PATH] [--keep]
--
-- The default project is tests/lua_to_sb3/projects/pen_garden.lua.

local is_windows = package.config:sub(1, 1) == "\\"

local function msys_to_windows(path)
  local drive, rest = path:match("^/([%a])/(.*)$")
  if drive then return drive:upper() .. ":/" .. rest end
  drive, rest = path:match("^/cygdrive/([%a])/(.*)$")
  if drive then return drive:upper() .. ":/" .. rest end
  return path
end

local function native(path)
  if is_windows then
    path = msys_to_windows(path)
    return (path:gsub("/", "\\"))
  end
  return path
end

local function home_dir()
  if is_windows then
    local profile = os.getenv("USERPROFILE")
    if profile and profile ~= "" then return profile end
  end
  return os.getenv("HOME") or os.getenv("USERPROFILE") or ""
end

local function quote(text)
  if text:find(" ", 1, true) then return '"' .. text .. '"' end
  return text
end

local function resolve_exe(path)
  local handle = io.open(native(path), "rb")
  if handle then handle:close(); return path end
  handle = io.open(native(path .. ".exe"), "rb")
  if handle then handle:close(); return path .. ".exe" end
  return path
end

local function current_dir()
  if io.popen then
    local ok, handle = pcall(io.popen, is_windows and "cd" or "pwd")
    if ok and handle then
      local dir = handle:read("*l")
      handle:close()
      if dir then
        dir = dir:gsub("\r$", "")
        if dir ~= "" then return dir end
      end
    end
  end
  return (os.getenv("PWD") or "."):gsub("[/\\]+$", "")
end

local function temp_dir()
  local dir = nil
  if is_windows then
    for _, candidate in ipairs({ os.getenv("TEMP"), os.getenv("TMP"), os.getenv("TMPDIR") }) do
      if candidate and candidate ~= "" and (candidate:find(":", 1, true) or candidate:find("\\", 1, true)) then
        dir = candidate
        break
      end
    end
  end
  if not dir then
    dir = os.getenv("TMPDIR") or os.getenv("TEMP") or os.getenv("TMP") or "/tmp"
  end
  if is_windows then dir = msys_to_windows(dir) end
  return (dir:gsub("[/\\]+$", ""))
end

local counter = 0
local process_token = (tostring({}):match("(%x+)$") or "0") .. "-" .. tostring(os.time()) .. "-" .. tostring(math.random(0, 0x7fffffff))
local function temp_path(suffix)
  counter = counter + 1
  local dir = temp_dir()
  local sep = dir:find("\\", 1, true) and "\\" or "/"
  return dir .. sep .. "s2l-e2e-" .. process_token .. "-" .. tostring(counter) .. (suffix or "")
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

local function run(exe, args, extra_env, cwd)
  local out_path = temp_path(".out")
  local err_path = temp_path(".err")
  local command = env_prefix(extra_env or {}) .. quote(native(exe)) .. " " .. args ..
    " > " .. quote(out_path) .. " 2> " .. quote(err_path)
  if cwd then
    if is_windows then
      command = 'cd /d "' .. native(cwd) .. '" && ' .. command
    else
      command = 'cd "' .. cwd .. '" && ' .. command
    end
  end
  local ok, _, code = os.execute(command)
  local stdout = read_file(out_path) or ""
  local stderr = read_file(err_path) or ""
  os.remove(out_path)
  os.remove(err_path)
  if ok == true then code = 0
  elseif type(code) ~= "number" then code = 1 end
  return code, stdout, stderr
end

-- -- minimal JSON decoder ----------------------------------------------------

local array_mt = { __array = true }
local function is_array(value)
  local mt = getmetatable(value)
  return mt ~= nil and mt.__array == true
end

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
      if c == '"' then pos = pos + 1; break
      elseif c == "\\" then
        local esc = text:sub(pos + 1, pos + 1)
        local map = { ['"'] = '"', ["\\"] = "\\", ["/"] = "/",
                      b = "\b", f = "\f", n = "\n", r = "\r", t = "\t" }
        if esc == "u" then
          out[#out + 1] = utf8.char(tonumber(text:sub(pos + 2, pos + 5), 16))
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
      local arr = setmetatable({}, array_mt)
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
      pos = pos + 4; return true
    elseif text:sub(pos, pos + 4) == "false" then
      pos = pos + 5; return false
    elseif text:sub(pos, pos + 3) == "null" then
      pos = pos + 4; return nil
    end
    return parse_number()
  end
  return parse_value()
end

-- -- inputs.lua synthesis (same contract as tests/harness/differential.lua) ---

local function lua_number(value)
  if type(value) == "boolean" then return value and "1" or "0" end
  if type(value) ~= "number" then return "0" end
  if value == math.floor(value) and math.abs(value) < 1e16 then
    return string.format("%d", value)
  end
  return string.format("%.17g", value)
end

local function lua_string(value)
  return string.format("%q", tostring(value))
end

local function new_array()
  return setmetatable({}, array_mt)
end

local function sorted_keys(tbl)
  local keys = {}
  for key in pairs(tbl) do keys[#keys + 1] = key end
  table.sort(keys, function(a, b)
    if type(a) == type(b) then
      if type(a) == "number" then return a < b end
      return tostring(a) < tostring(b)
    end
    return tostring(a) < tostring(b)
  end)
  return keys
end

local function json_escape_string(text)
  local out = {}
  for i = 1, #text do
    local c = text:sub(i, i)
    local b = c:byte()
    if c == '"' then out[#out + 1] = '\\"'
    elseif c == "\\" then out[#out + 1] = "\\\\"
    elseif b == 8 then out[#out + 1] = "\\b"
    elseif b == 9 then out[#out + 1] = "\\t"
    elseif b == 10 then out[#out + 1] = "\\n"
    elseif b == 12 then out[#out + 1] = "\\f"
    elseif b == 13 then out[#out + 1] = "\\r"
    elseif b < 32 then out[#out + 1] = string.format("\\u%04x", b)
    else out[#out + 1] = c end
  end
  return '"' .. table.concat(out) .. '"'
end

local function json_encode(value)
  local t = type(value)
  if value == nil then return "null"
  elseif t == "boolean" then return value and "true" or "false"
  elseif t == "number" then
    if value ~= value or value == math.huge or value == -math.huge then return "null" end
    return lua_number(value)
  elseif t == "string" then return json_escape_string(value)
  elseif t == "table" then
    if is_array(value) then
      local parts = {}
      for i = 1, #value do parts[#parts + 1] = json_encode(value[i]) end
      return "[" .. table.concat(parts, ",") .. "]"
    end
    local parts = {}
    for _, key in ipairs(sorted_keys(value)) do
      parts[#parts + 1] = json_escape_string(tostring(key)) .. ":" .. json_encode(value[key])
    end
    return "{" .. table.concat(parts, ",") .. "}"
  end
  return "null"
end

-- The compiler lowers locals and nested tables to hidden Scratch
-- variables/lists named `name$N` (nested table paths contain dots, e.g.
-- `cfg.player$2`). The Lua runtime keeps them as Lua locals, so strip hidden
-- names from both traces before the frame-by-frame comparison.
local function strip_hidden_fields(value)
  if type(value) ~= "table" then return value end
  if is_array(value) then
    for i = 1, #value do strip_hidden_fields(value[i]) end
    return value
  end
  if type(value.targets) == "table" then
    for _, target in ipairs(value.targets) do
      for _, field in ipairs({ "variables", "lists" }) do
        local map = target[field]
        if type(map) == "table" then
          for name in pairs(map) do
            if type(name) == "string" and name:find("$", 1, true) then
              map[name] = nil
            end
          end
        end
      end
    end
  end
  return value
end

local function filter_trace_hidden(input_path, output_path)
  local text = read_file(input_path)
  if not text then return false end
  local out = {}
  for line in text:gmatch("[^\n]+") do
    if line:match("%S") then
      local decoded, value = pcall(json_decode, line)
      if not decoded then return false end
      out[#out + 1] = json_encode(strip_hidden_fields(value))
    end
  end
  local handle = io.open(output_path, "wb")
  if not handle then return false end
  handle:write(table.concat(out, "\n") .. "\n")
  handle:close()
  return true
end

local function lua_key(key)
  if type(key) == "number" then return "[" .. lua_number(key) .. "]" end
  if type(key) == "string" and key:match("^[%a_][%w_]*$") then return key end
  return "[" .. lua_string(tostring(key)) .. "]"
end

local function lua_serialize(value, indent)
  indent = indent or ""
  local t = type(value)
  if t == "boolean" then return value and "true" or "false"
  elseif t == "number" then return lua_number(value)
  elseif t == "string" then return lua_string(value)
  elseif t == "table" then
    if is_array(value) then
      if #value == 0 then return "{}" end
      local parts = {}
      for i = 1, #value do parts[#parts + 1] = lua_serialize(value[i], indent .. "  ") end
      return "{ " .. table.concat(parts, ", ") .. " }"
    end
    local keys = sorted_keys(value)
    if #keys == 0 then return "{}" end
    local parts = {}
    for _, key in ipairs(keys) do
      parts[#parts + 1] = indent .. "  " .. lua_key(key) .. " = " ..
        lua_serialize(value[key], indent .. "  ")
    end
    return "{\n" .. table.concat(parts, ",\n") .. ",\n" .. indent .. "}"
  end
  return "nil"
end

local function event_frame(event)
  local frame = math.floor(tonumber(event.frame) or 0)
  if frame < 0 then frame = 0 end
  return frame
end

-- Normalize a declarative input plan into the event stream both engines
-- consume.  Supported plan keys:
--   keys        [{frame, key, down}]            raw key down/up
--   key_presses [{frame, key, duration?}]       down at frame, up at frame+duration
--   mouse       [{frame, x?, y?, down?}]        mouse move and/or button state
--   clicks      [{frame, x?, y?}]               one-frame click (down, up next frame)
--   drag        [{start, end?, from_x, from_y, to_x, to_y}]
--   answers     [{frame, answer, force?}]       ask-and-wait answers
local function normalize_plan(frames, inputs)
  local raw_keys, raw_mouse, raw_answers = {}, {}, {}
  local seq = 0
  local function add_key(frame, key, down)
    seq = seq + 1
    raw_keys[#raw_keys + 1] = { frame = frame, key = key, down = down, seq = seq }
  end
  local function add_mouse(frame, x, y, down, priority)
    seq = seq + 1
    raw_mouse[#raw_mouse + 1] = {
      frame = frame, x = x, y = y, down = down, seq = seq, priority = priority or 1,
    }
  end
  local function add_answer(frame, answer, force)
    seq = seq + 1
    raw_answers[#raw_answers + 1] = {
      frame = frame, answer = answer, force = force, seq = seq,
    }
  end

  for _, event in ipairs(inputs.keys or {}) do
    if event.key == nil then error("keys event needs a key") end
    add_key(event_frame(event), tostring(event.key), event.down ~= false)
  end
  for _, event in ipairs(inputs.key_presses or {}) do
    if event.key == nil then error("key_presses event needs a key") end
    local frame = event_frame(event)
    local duration = math.floor(tonumber(event.duration) or 1)
    if duration < 1 then duration = 1 end
    add_key(frame, tostring(event.key), true)
    add_key(frame + duration, tostring(event.key), false)
  end
  for _, event in ipairs(inputs.mouse or {}) do
    local x, y, down = nil, nil, nil
    if event.x ~= nil then x = tonumber(event.x) or 0 end
    if event.y ~= nil then y = tonumber(event.y) or 0 end
    if event.down ~= nil then down = event.down == true end
    add_mouse(event_frame(event), x, y, down, 1)
  end
  for _, event in ipairs(inputs.clicks or {}) do
    local frame = event_frame(event)
    local x, y = nil, nil
    if event.x ~= nil then x = tonumber(event.x) or 0 end
    if event.y ~= nil then y = tonumber(event.y) or 0 end
    add_mouse(frame, x, y, true, 1)
    add_mouse(frame + 1, nil, nil, false, 0)
  end
  for _, event in ipairs(inputs.drag or {}) do
    local start_frame = event_frame({ frame = event.start or event.frame or 0 })
    local end_frame = event["end"] ~= nil and event_frame({ frame = event["end"] }) or start_frame
    if end_frame < start_frame then end_frame = start_frame end
    local from_x = tonumber(event.from_x or event.x1 or event.x or 0) or 0
    local from_y = tonumber(event.from_y or event.y1 or event.y or 0) or 0
    local to_x = tonumber(event.to_x or event.x2 or from_x) or from_x
    local to_y = tonumber(event.to_y or event.y2 or from_y) or from_y
    add_mouse(start_frame, from_x, from_y, true, 1)
    local span = end_frame - start_frame
    for frame = start_frame + 1, end_frame do
      local t = span > 0 and (frame - start_frame) / span or 1
      add_mouse(frame, from_x + (to_x - from_x) * t, from_y + (to_y - from_y) * t, nil, 1)
    end
    add_mouse(end_frame + 1, to_x, to_y, false, 0)
  end
  for _, event in ipairs(inputs.answers or {}) do
    add_answer(event_frame(event), tostring(event.answer or ""), event.force == true)
  end

  table.sort(raw_keys, function(a, b)
    if a.frame ~= b.frame then return a.frame < b.frame end
    return a.seq < b.seq
  end)
  table.sort(raw_mouse, function(a, b)
    if a.frame ~= b.frame then return a.frame < b.frame end
    if a.priority ~= b.priority then return a.priority < b.priority end
    return a.seq < b.seq
  end)
  table.sort(raw_answers, function(a, b)
    if a.frame ~= b.frame then return a.frame < b.frame end
    return a.seq < b.seq
  end)

  local normalized = {
    keys = new_array(),
    mouse = new_array(),
    clicks = new_array(),
    answers = new_array(),
  }
  local lua_frames = {}
  local lua_answers = new_array()
  local keys_state = {}
  local mouse_x, mouse_y, mouse_down = 0, 0, false
  local key_index, mouse_index, answer_index = 1, 1, 1

  for frame = 0, frames - 1 do
    local frame_key_events = new_array()
    while key_index <= #raw_keys and raw_keys[key_index].frame <= frame do
      local event = raw_keys[key_index]
      key_index = key_index + 1
      if event.down then keys_state[event.key] = true else keys_state[event.key] = nil end
      frame_key_events[#frame_key_events + 1] = { key = event.key, down = event.down }
      normalized.keys[#normalized.keys + 1] = {
        frame = event.frame, key = event.key, down = event.down,
      }
    end
    local frame_mouse_events = new_array()
    while mouse_index <= #raw_mouse and raw_mouse[mouse_index].frame <= frame do
      local event = raw_mouse[mouse_index]
      mouse_index = mouse_index + 1
      if event.x ~= nil then mouse_x = event.x end
      if event.y ~= nil then mouse_y = event.y end
      if event.down ~= nil then mouse_down = event.down end
      local entry = {}
      if event.x ~= nil then entry.x = event.x end
      if event.y ~= nil then entry.y = event.y end
      if event.down ~= nil then entry.down = event.down end
      frame_mouse_events[#frame_mouse_events + 1] = entry
      local wire = { frame = event.frame }
      if event.x ~= nil then wire.x = event.x end
      if event.y ~= nil then wire.y = event.y end
      if event.down ~= nil then wire.down = event.down end
      normalized.mouse[#normalized.mouse + 1] = wire
    end
    while answer_index <= #raw_answers and raw_answers[answer_index].frame <= frame do
      local event = raw_answers[answer_index]
      answer_index = answer_index + 1
      local wire = { frame = event.frame, answer = event.answer }
      if event.force then wire.force = true end
      normalized.answers[#normalized.answers + 1] = wire
      local lua_wire = { frame = event.frame, answer = event.answer }
      if event.force then lua_wire.force = true end
      lua_answers[#lua_answers + 1] = lua_wire
    end
    local names = sorted_keys(keys_state)
    local keys_array = new_array()
    for _, name in ipairs(names) do keys_array[#keys_array + 1] = name end
    lua_frames[frame] = {
      keys = keys_array,
      key_events = frame_key_events,
      mouse_events = frame_mouse_events,
      mouse_x = mouse_x,
      mouse_y = mouse_y,
      mouse_down = mouse_down,
    }
  end

  return normalized, { frames = lua_frames, answers = lua_answers }
end

local function build_inputs_lua(frames, inputs)
  local normalized, lua_inputs = normalize_plan(frames, inputs)
  local lines = {
    "-- Generated by tests/lua_to_sb3/run_e2e.lua from the project inputs.",
    "return " .. lua_serialize(lua_inputs, ""),
  }
  return table.concat(lines, "\n") .. "\n", json_encode(normalized) .. "\n"
end

-- -- main --------------------------------------------------------------------

local DEFAULT_PROJECTS = {
  "tests/lua_to_sb3/projects/pen_garden.lua",
  "tests/lua_to_sb3/projects/input_lab.lua",
  "tests/lua_to_sb3/projects/idiomatic.lua",
}

local options = {
  frames = 45,
  seed = 12345,
  fields = "all",
  keep = false,
}
local index = 1
while index <= #arg do
  local option = arg[index]
  if option == "--project" then
    index = index + 1; options.project = arg[index]
  elseif option == "--inputs" then
    index = index + 1; options.inputs = arg[index]
  elseif option == "--frames" then
    index = index + 1; options.frames = tonumber(arg[index])
  elseif option == "--seed" then
    index = index + 1; options.seed = tonumber(arg[index])
  elseif option == "--fields" then
    index = index + 1; options.fields = arg[index]
  elseif option == "--lua" then
    index = index + 1; options.lua = arg[index]
  elseif option == "--node" then
    index = index + 1; options.node = arg[index]
  elseif option == "--s2l" then
    index = index + 1; options.s2l = arg[index]
  elseif option == "--slc" then
    index = index + 1; options.slc = arg[index]
  elseif option == "--keep" then
    options.keep = true
  else
    io.stderr:write("run_e2e: unknown option " .. option .. "\n")
    os.exit(2)
  end
  index = index + 1
end

local root = current_dir()
local home = home_dir()
local lua = options.lua or os.getenv("LUA") or os.getenv("S2L_LUA")
if not lua then
  local candidate = home .. "/.capy/work/ref/" .. (is_windows and "lua.exe" or "lua")
  local handle = io.open(native(candidate), "rb")
  if handle then
    handle:close()
    lua = candidate
  else
    lua = "lua"
  end
end
lua = resolve_exe(lua)
local node = options.node or os.getenv("NODE") or "node"
local s2l = resolve_exe(options.s2l or (root .. "/bin/s2l"))

local node_path = os.getenv("NODE_PATH")
if not node_path or node_path == "" then
  local candidate = home .. "/.capy/work/ref/node_modules"
  local handle = io.open(native(candidate .. "/scratch-vm/package.json"), "rb")
  if handle then
    handle:close()
    node_path = native(candidate)
  end
elseif is_windows then
  node_path = native(node_path)
end

local slc = nil
do
  local candidate = options.slc or (root .. "/c/bin/slc")
  local handle = io.open(resolve_exe(candidate), "rb")
  if handle then
    handle:close()
    slc = resolve_exe(candidate)
  elseif options.slc then
    slc = resolve_exe(options.slc)
  end
end

local function run_one(project, inputs_path)
  local base = project:match("([^/\\]+)%.lua$") or "project"
  local sb3 = temp_path("-" .. base .. ".sb3")
  local ref_trace = temp_path("-ref.jsonl")
  local lua_trace = temp_path("-lua.jsonl")
  local slc_trace = temp_path("-slc.jsonl")
  local ref_filtered = temp_path("-ref-filtered.jsonl")
  local lua_filtered = temp_path("-lua-filtered.jsonl")
  local slc_filtered = temp_path("-slc-filtered.jsonl")
  local inputs_lua = temp_path("-inputs.lua")
  local inputs_json = temp_path("-inputs.json")
  local ok = true
  local message = ""

  local code, _, stderr = run(s2l, "compile " .. quote(native(project)) ..
    " -o " .. quote(native(sb3)))
  if code ~= 0 then
    ok = false
    message = "compile failed: " .. stderr
  else
    local inputs_text = read_file(inputs_path)
    local decoded, inputs = pcall(json_decode, inputs_text or "{}")
    if not decoded then
      ok = false
      message = "invalid inputs JSON: " .. tostring(inputs)
    else
      local lua_inputs_text, normalized_json
      local norm_ok, norm_err = pcall(function()
        lua_inputs_text, normalized_json = build_inputs_lua(options.frames, inputs)
      end)
      if not norm_ok then
        ok = false
        message = "invalid input plan: " .. tostring(norm_err)
      else
        local handle = io.open(inputs_lua, "wb")
        handle:write(lua_inputs_text)
        handle:close()
        handle = io.open(inputs_json, "wb")
        handle:write(normalized_json)
        handle:close()
        local ref_code, _, ref_err = run(node,
          quote(native(root .. "/tests/harness/run_sb3.js")) .. " " ..
          quote(native(sb3)) .. " --frames " .. options.frames .. " --seed " .. options.seed ..
          " --inputs " .. quote(native(inputs_json)) ..
          " --fields " .. options.fields ..
          " --trace " .. quote(native(ref_trace)) .. " --quiet",
          node_path and { NODE_PATH = node_path } or nil)
        if ref_code ~= 0 then
          ok = false
          message = "scratch-vm failed: " .. ref_err
        else
          local lua_code, lua_out, lua_err = run(lua,
            quote(native(root .. "/tests/lua_to_sb3/run_project.lua")) .. " " ..
            quote(native(project)), {
              S2L_FRAMES = tostring(options.frames),
              S2L_SEED = tostring(options.seed),
              S2L_TRACE = "1",
              S2L_INPUTS = native(inputs_lua),
            })
          if lua_code ~= 0 then
            ok = false
            message = "lua run failed: " .. lua_err
          else
            local handle_out = io.open(lua_trace, "wb")
            handle_out:write(lua_out)
            handle_out:close()
            if not filter_trace_hidden(ref_trace, ref_filtered) or
                not filter_trace_hidden(lua_trace, lua_filtered) then
              ok = false
              message = "cannot filter hidden trace fields"
            else
              local compare_code, compare_out, compare_err = run(lua,
                quote(native(root .. "/tests/harness/compare_traces.lua")) .. " " ..
                quote(native(ref_filtered)) .. " " .. quote(native(lua_filtered)) ..
                " --ignore-hidden-vars")
              if compare_code ~= 0 then
                ok = false
                message = (compare_err ~= "" and compare_err or compare_out)
              else
                print("lua  " .. (compare_out:gsub("%s+$", "")))
              end
            end
          end
          if ok and slc then
            local slc_code, slc_out, slc_err = run(slc,
              "run " .. quote(native(root .. "/tests/lua_to_sb3/run_project.lua")), {
                S2L_PROJECT = native(project),
                S2L_FRAMES = tostring(options.frames),
                S2L_SEED = tostring(options.seed),
                S2L_TRACE = "1",
                S2L_INPUTS = native(inputs_lua),
              })
            if slc_code ~= 0 then
              ok = false
              message = "slc run failed: " .. slc_err
            else
              local handle_slc = io.open(slc_trace, "wb")
              handle_slc:write(slc_out)
              handle_slc:close()
              if not filter_trace_hidden(slc_trace, slc_filtered) then
                ok = false
                message = "cannot filter hidden slc trace fields"
              else
                local compare_code, compare_out, compare_err = run(lua,
                  quote(native(root .. "/tests/harness/compare_traces.lua")) .. " " ..
                  quote(native(ref_filtered)) .. " " .. quote(native(slc_filtered)) ..
                  " --ignore-hidden-vars")
                if compare_code ~= 0 then
                  ok = false
                  message = "slc trace differs: " .. (compare_err ~= "" and compare_err or compare_out)
                else
                  print("slc  " .. (compare_out:gsub("%s+$", "")))
                end
              end
            end
          end
        end
      end
    end
  end

  if ok then
    print("ok   " .. project .. " (" .. options.frames .. " frames, seed " ..
      options.seed .. ", fields " .. options.fields .. ")")
  else
    print("FAIL " .. project)
    if message ~= "" then print("  " .. message:gsub("\n", "\n  ")) end
  end

  if options.keep then
    print("  kept " .. sb3)
    print("  kept " .. ref_trace)
    print("  kept " .. lua_trace)
    print("  kept " .. slc_trace)
    print("  kept " .. ref_filtered)
    print("  kept " .. lua_filtered)
    print("  kept " .. slc_filtered)
    print("  kept " .. inputs_lua)
    print("  kept " .. inputs_json)
  else
    os.remove(sb3)
    os.remove(ref_trace)
    os.remove(lua_trace)
    os.remove(slc_trace)
    os.remove(ref_filtered)
    os.remove(lua_filtered)
    os.remove(slc_filtered)
    os.remove(inputs_lua)
    os.remove(inputs_json)
  end
  return ok
end

local jobs = {}
if options.project then
  local inputs_path = options.inputs
  if not inputs_path then
    inputs_path = options.project:gsub("%.lua$", ".inputs.json")
  end
  jobs[1] = { project = options.project, inputs = inputs_path }
else
  if options.inputs then
    io.stderr:write("run_e2e: --inputs requires --project\n")
    os.exit(2)
  end
  for _, project in ipairs(DEFAULT_PROJECTS) do
    jobs[#jobs + 1] = {
      project = project,
      inputs = project:gsub("%.lua$", ".inputs.json"),
    }
  end
end

local all_ok = true
for _, job in ipairs(jobs) do
  if not run_one(job.project, job.inputs) then
    all_ok = false
  end
end
if not all_ok then os.exit(1) end
