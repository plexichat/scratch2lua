-- Differential harness: decompile every fixture with the C s2l, run the
-- generated Lua and the scratch-vm reference, and compare their traces.
--
--   lua tests/harness/differential.lua [--fixtures DIR] [--manifest FILE]
--       [--only NAME] [--lua PATH] [--node PATH] [--s2l PATH] [--keep]
--
-- The reference runner is tests/harness/run_sb3.js (Node + scratch-vm); the
-- comparator is tests/harness/compare_traces.lua.  No Python is involved.

local is_windows = package.config:sub(1, 1) == "\\"

local function native(path)
  if is_windows then return (path:gsub("/", "\\")) end
  return path
end

local function quote(text)
  if text:find(" ", 1, true) then return '"' .. text .. '"' end
  return text
end

local function resolve_exe(path)
  local handle = io.open(path, "rb")
  if handle then handle:close(); return path end
  handle = io.open(path .. ".exe", "rb")
  if handle then handle:close(); return path .. ".exe" end
  return path
end

-- Some Lua builds register io.popen as a stub that raises instead of omitting
-- it, so the call is pcall'd and the shell's PWD is the fallback.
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
  local dir = os.getenv("TMPDIR") or os.getenv("TEMP") or os.getenv("TMP") or "/tmp"
  return (dir:gsub("[/\\]+$", ""))
end

local counter = 0
local process_token = (tostring({}):match("(%x+)$") or "0") .. "-" .. tostring(os.time()) .. "-" .. tostring(math.random(0, 0x7fffffff))
local function temp_path(suffix)
  counter = counter + 1
  local dir = temp_dir()
  local sep = dir:find("\\", 1, true) and "\\" or "/"
  return dir .. sep .. "s2l-diff-" .. process_token .. "-" .. tostring(counter) .. (suffix or "")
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

-- -- inputs.lua synthesis ----------------------------------------------------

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

local function event_frame(event)
  return tonumber(event.frame) or 0
end

local function build_inputs_lua(frames, inputs)
  local keys = {}
  local mouse_x, mouse_y, mouse_down = 0, 0, false
  local key_events = inputs.keys or {}
  local mouse_events = inputs.mouse or {}
  local click_events = inputs.clicks or {}
  local answer_events = inputs.answers or {}
  local username_events = inputs.username or {}
  local loudness_events = inputs.loudness or {}
  table.sort(key_events, function(a, b) return event_frame(a) < event_frame(b) end)
  table.sort(mouse_events, function(a, b) return event_frame(a) < event_frame(b) end)
  table.sort(click_events, function(a, b) return event_frame(a) < event_frame(b) end)
  table.sort(answer_events, function(a, b) return event_frame(a) < event_frame(b) end)
  table.sort(username_events, function(a, b) return event_frame(a) < event_frame(b) end)
  table.sort(loudness_events, function(a, b) return event_frame(a) < event_frame(b) end)
  local key_index, mouse_index, click_index = 1, 1, 1
  local answer_index, username_index, loudness_index = 1, 1, 1
  local due_answers = {}
  local username_value, loudness_value = nil, nil
  local release_frame = nil
  local lines = {
    "-- Generated by tests/harness/differential.lua from fixture inputs.",
    "return {",
  }
  for frame = 0, frames - 1 do
    if release_frame and frame >= release_frame then
      mouse_down = false
      release_frame = nil
    end
    while key_index <= #key_events and event_frame(key_events[key_index]) <= frame do
      local event = key_events[key_index]
      key_index = key_index + 1
      local name = tostring(event.key or "")
      if event.down ~= false then
        keys[name] = true
      else
        keys[name] = nil
      end
    end
    while mouse_index <= #mouse_events and event_frame(mouse_events[mouse_index]) <= frame do
      local event = mouse_events[mouse_index]
      mouse_index = mouse_index + 1
      if event.x ~= nil then mouse_x = tonumber(event.x) or 0 end
      if event.y ~= nil then mouse_y = tonumber(event.y) or 0 end
      if event.down ~= nil then mouse_down = event.down == true end
    end
    local click_this_frame = false
    while click_index <= #click_events and event_frame(click_events[click_index]) <= frame do
      local event = click_events[click_index]
      click_index = click_index + 1
      if event.x ~= nil then mouse_x = tonumber(event.x) or 0 end
      if event.y ~= nil then mouse_y = tonumber(event.y) or 0 end
      click_this_frame = true
      mouse_down = true
      release_frame = frame + 1
    end
    while answer_index <= #answer_events and event_frame(answer_events[answer_index]) <= frame do
      local event = answer_events[answer_index]
      due_answers[#due_answers + 1] = {
        index = answer_index,
        value = event.answer == nil and "" or tostring(event.answer),
      }
      answer_index = answer_index + 1
    end
    while username_index <= #username_events and event_frame(username_events[username_index]) <= frame do
      local event = username_events[username_index]
      username_index = username_index + 1
      username_value = event.username == nil and "" or tostring(event.username)
    end
    while loudness_index <= #loudness_events and event_frame(loudness_events[loudness_index]) <= frame do
      local event = loudness_events[loudness_index]
      loudness_index = loudness_index + 1
      loudness_value = tonumber(event.loudness) or 0
    end
    local names = {}
    for name in pairs(keys) do names[#names + 1] = name end
    table.sort(names)
    local quoted = {}
    for _, name in ipairs(names) do quoted[#quoted + 1] = lua_string(name) end
    local keys_literal = #quoted > 0 and ("{ " .. table.concat(quoted, ", ") .. " }") or "{}"
    local entry = string.format(
      "  [%d] = { keys = %s, mouse_x = %s, mouse_y = %s, mouse_down = %s",
      frame, keys_literal, lua_number(mouse_x), lua_number(mouse_y), lua_number(mouse_down))
    if click_this_frame then entry = entry .. ", click = true" end
    if #due_answers > 0 then
      local parts = {}
      for _, item in ipairs(due_answers) do
        parts[#parts + 1] = "[" .. item.index .. "] = " .. lua_string(item.value)
      end
      entry = entry .. ", answer = { " .. table.concat(parts, ", ") .. " }"
    end
    if username_value ~= nil then
      entry = entry .. ", username = " .. lua_string(username_value)
    end
    if loudness_value ~= nil then
      entry = entry .. ", loudness = " .. lua_number(loudness_value)
    end
    lines[#lines + 1] = entry .. " },"
  end
  lines[#lines + 1] = "}"
  return table.concat(lines, "\n") .. "\n"
end

-- -- main -------------------------------------------------------------------

local options = {
  fixtures = "tests/fixtures/generated",
  manifest = "tests/fixtures/manifest.json",
  only = nil,
  keep = false,
}
local index = 1
while index <= #arg do
  local option = arg[index]
  if option == "--fixtures" then
    index = index + 1
    options.fixtures = arg[index]
  elseif option == "--manifest" then
    index = index + 1
    options.manifest = arg[index]
  elseif option == "--only" then
    index = index + 1
    options.only = arg[index]
  elseif option == "--keep" then
    options.keep = true
  elseif option == "--lua" then
    index = index + 1
    options.lua = arg[index]
  elseif option == "--node" then
    index = index + 1
    options.node = arg[index]
  elseif option == "--s2l" then
    index = index + 1
    options.s2l = arg[index]
  else
    io.stderr:write("differential: unknown option " .. option .. "\n")
    os.exit(2)
  end
  index = index + 1
end

local root = current_dir()
local home = os.getenv("HOME") or os.getenv("USERPROFILE") or ""
local lua = resolve_exe(options.lua or os.getenv("LUA") or os.getenv("S2L_LUA") or
  (home .. "/.capy/work/ref/" .. (is_windows and "lua.exe" or "lua")))
local node = options.node or os.getenv("NODE") or "node"
local s2l = resolve_exe(options.s2l or (root .. "/bin/s2l"))

local manifest_text = read_file(options.manifest)
if not manifest_text then
  io.stderr:write("differential: cannot read " .. options.manifest .. "\n")
  os.exit(2)
end
local manifest = json_decode(manifest_text)
local scenarios = manifest.scenarios or {}

local node_path = os.getenv("NODE_PATH")
if not node_path or node_path == "" then
  local candidate = home .. "/.capy/work/ref/node_modules"
  local handle = io.open(candidate .. "/scratch-vm/package.json", "rb")
  if handle then
    handle:close()
    node_path = candidate
  end
end

local total = 0
local failures = 0
for _, scenario in ipairs(scenarios) do
  local name = scenario.name
  if not options.only or name == options.only then
    total = total + 1
    local sb3 = options.fixtures .. "/" .. name .. ".sb3"
    local out_dir = temp_path("-" .. name)
    local frames = tonumber(scenario.frames) or 30
    local seed = tonumber(scenario.seed) or 0
    local clock_local = scenario.clock_local
    local ok = true
    local message = ""

    local code, _, stderr = run(s2l, "decompile " .. quote(native(sb3)) ..
      " -o " .. quote(native(out_dir)) .. " --no-stdlib")
    if code ~= 0 then
      ok = false
      message = "decompile failed: " .. stderr
    else
      local inputs = scenario.inputs or {}
      local inputs_path = out_dir .. "/inputs.lua"
      local handle = io.open(inputs_path, "wb")
      handle:write(build_inputs_lua(frames, inputs))
      handle:close()

      local ref_trace = temp_path("-" .. name .. "-ref.jsonl")
      local node_args = quote(native(root .. "/tests/harness/run_sb3.js")) .. " " ..
        quote(native(sb3)) .. " --frames " .. frames .. " --seed " .. seed ..
        " --trace " .. quote(native(ref_trace)) .. " --quiet"
      if clock_local then
        node_args = node_args .. " --clock-local " .. quote(clock_local)
      end
      local ref_code, _, ref_err = run(node,
        node_args,
        node_path and { NODE_PATH = node_path } or nil)
      if ref_code ~= 0 then
        ok = false
        message = "reference failed: " .. ref_err
      else
        local lua_trace = temp_path("-" .. name .. "-lua.jsonl")
        local lua_code, lua_out, lua_err = run(lua, "main.lua", {
          S2L_FRAMES = tostring(frames),
          S2L_SEED = tostring(seed),
          S2L_TRACE = "1",
          S2L_TRACE_LISTS = "1",
          S2L_CLOCK_LOCAL = clock_local,
          LUA_PATH = root .. "/stdlib/?.lua;" .. root .. "/stdlib/?/init.lua;;",
        }, out_dir)
        if lua_code ~= 0 then
          ok = false
          message = "lua run failed: " .. lua_err
        else
          local handle_out = io.open(lua_trace, "wb")
          handle_out:write(lua_out)
          handle_out:close()
          local compare_code, compare_out, compare_err = run(lua,
            quote(native(root .. "/tests/harness/compare_traces.lua")) .. " " ..
            quote(native(lua_trace)) .. " " .. quote(native(ref_trace)))
          if compare_code ~= 0 then
            ok = false
            message = (compare_err ~= "" and compare_err or compare_out)
          end
        end
        os.remove(lua_trace)
      end
      os.remove(ref_trace)
    end

    if ok then
      print("ok   " .. name)
    else
      failures = failures + 1
      print("FAIL " .. name)
      if message ~= "" then print("  " .. message:gsub("\n", "\n  ")) end
    end

    if not options.keep then
      os.execute((is_windows and 'rmdir /s /q "' or 'rm -rf "') .. native(out_dir) .. '"')
    else
      print("  kept " .. out_dir)
    end
  end
end

print(string.format("\n%d/%d fixtures matched", total - failures, total))
if failures > 0 then
  os.exit(1)
end
