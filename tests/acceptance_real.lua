-- Acceptance smoke test for real, large Scratch projects.
--
--   lua tests/acceptance_real.lua [--dir DIR] [--only a,b] [--json]
--
-- The projects are not checked in (one is 33 MB).  Put them in
-- $S2L_REAL_DIR (default ~/.capy/work/ref/real) as blank.sb3, game2048.sb3,
-- physics.sb3 and mast3d.sb3.  Each project is decompiled with the C s2l
-- binary, checked for non-native dispatch shims, syntax-checked with Lua,
-- then run headlessly for N frames and its trace schema checked.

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
  return dir .. sep .. "s2l-accept-" .. process_token .. "-" .. tostring(counter) .. (suffix or "")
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
local JSON_NULL = {}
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
      pos = pos + 4; return JSON_NULL
    end
    return parse_number()
  end
  return parse_value()
end

-- -- emitted-code checks ----------------------------------------------------

local function strip_lua_literals(text)
  local out = {}
  local index = 1
  local length = #text
  while index <= length do
    local c = text:sub(index, index)
    if c == "-" and text:sub(index + 1, index + 1) == "-" then
      if text:sub(index + 2, index + 3) == "[[" then
        local close = text:find("]]", index + 4, true)
        index = close and (close + 2) or (length + 1)
      else
        local newline = text:find("\n", index, true)
        index = newline and (newline + 1) or (length + 1)
      end
      out[#out + 1] = " "
    elseif c == '"' or c == "'" then
      local mark = c
      index = index + 1
      while index <= length do
        local d = text:sub(index, index)
        if d == "\\" then index = index + 2
        elseif d == mark then index = index + 1; break
        else index = index + 1 end
      end
      out[#out + 1] = '"S"'
    else
      out[#out + 1] = c
      index = index + 1
    end
  end
  return table.concat(out)
end

local BANNED = {
  { "vm.run", "vm%s*%.%s*run" },
  { "exec{op=", "exec%s*{%s*op%s*=" },
  { "opcode", "opcode" },
  { "block table", "blocks?%s*%[" },
  { "dispatch function", "dispatch%w*%s*%(" },
  { "callback repeat", "scratch%.repeat_%s*%(" },
  { "callback forever", "scratch%.forever%s*%(" },
  { "callback repeat_until", "scratch%.repeat_until%s*%(" },
  { "empty-string plus", '""%s*%+' },
  { "empty-string plus", '%+%s*""' },
  { "empty-string minus", '""%s*%-' },
  { "empty-string minus", '%-%s*""' },
  { "empty-string numeric arg", 'scratch%.%w+%(%s*""%s*[,)]' },
  { "empty-string numeric arg", 'scratch%.%w+%([^,()]*,%s*""%s*[,)]' },
}

local function check_emitted(text)
  local code = strip_lua_literals(text)
  local hits = {}
  for _, entry in ipairs(BANNED) do
    if code:find(entry[2]) then hits[#hits + 1] = entry[1] end
  end
  if code:find("[A-Za-z_]%w*%.%[") then hits[#hits + 1] = "dot before bracket" end
  return hits
end

local function count_plain(text, needle)
  local count = 0
  local start = 1
  while true do
    local found = text:find(needle, start, true)
    if not found then break end
    count = count + 1
    start = found + #needle
  end
  return count
end

-- -- trace checks -----------------------------------------------------------

local REQUIRED = { "name", "clone", "x", "y", "direction", "size", "visible",
                   "costume", "variables", "lists" }

local function check_trace(text, frames)
  local lines = {}
  for line in text:gmatch("[^\n]+") do
    if line:match("%S") then lines[#lines + 1] = line end
  end
  if #lines ~= frames then
    return false, string.format("expected %d trace lines, got %d", frames, #lines)
  end
  for index, line in ipairs(lines) do
    local ok, row = pcall(json_decode, line)
    if not ok then
      return false, "line " .. (index - 1) .. " is not JSON: " .. tostring(row)
    end
    if row.frame == nil or row.targets == nil then
      return false, "line " .. (index - 1) .. " lacks frame/targets"
    end
    for _, target in ipairs(row.targets) do
      for _, key in ipairs(REQUIRED) do
        if target[key] == nil then
          return false, "line " .. (index - 1) .. " target " ..
            tostring(target.name) .. " missing " .. key
        end
      end
    end
  end
  return true, #lines .. " trace lines"
end

-- -- main -------------------------------------------------------------------

local options = { dir = os.getenv("S2L_REAL_DIR"), only = nil, json = false }
local index = 1
while index <= #arg do
  local option = arg[index]
  if option == "--dir" then
    index = index + 1
    options.dir = arg[index]
  elseif option == "--only" then
    index = index + 1
    options.only = {}
    for name in arg[index]:gmatch("[^,]+") do options.only[name] = true end
  elseif option == "--json" then
    options.json = true
  else
    io.stderr:write("acceptance_real: unknown option " .. option .. "\n")
    os.exit(2)
  end
  index = index + 1
end

local home = os.getenv("HOME") or os.getenv("USERPROFILE") or ""
local source = options.dir or (home .. "/.capy/work/ref/real")
local root = current_dir()
local s2l = resolve_exe(root .. "/bin/s2l")
local lua = resolve_exe(os.getenv("LUA") or os.getenv("S2L_LUA") or (home .. "/.capy/work/ref/" .. (is_windows and "lua.exe" or "lua")))

local PROJECTS = {
  { file = "blank.sb3", frames = 5, min_targets = 2 },
  { file = "game2048.sb3", frames = 30, min_targets = 10 },
  { file = "physics.sb3", frames = 30, min_targets = 6 },
  { file = "mast3d.sb3", frames = 30, min_targets = 20 },
  -- Breadth set: projects from Scratch that exercise paths the four above do
  -- not (numeric custom-block placeholders, string parameters, lists that grow
  -- past 200k items, duplicate variable names, heavy warp render loops).
  { file = "paint-with-gobo.sb3", frames = 30, min_targets = 4 },
  { file = "raycaster.sb3", frames = 30, min_targets = 3 },
  { file = "music-maker.sb3", frames = 30, min_targets = 20 },
  { file = "pen-platformer.sb3", frames = 30, min_targets = 5 },
  { file = "frog-clicker.sb3", frames = 30, min_targets = 20 },
  { file = "dodge-the-stars.sb3", frames = 30, min_targets = 20 },
  { file = "jupiter.sb3", frames = 30, min_targets = 20 },
  { file = "paper-minecraft.sb3", frames = 30, min_targets = 25 },
}

local available = {}
for _, project in ipairs(PROJECTS) do
  local path = source .. "/" .. project.file
  local handle = io.open(path, "rb")
  if handle then
    handle:close()
    if not options.only or options.only[project.file] then
      available[#available + 1] = project
    end
  end
end

if #available == 0 then
  io.stderr:write("skip: no real projects in " .. source .. "\n")
  os.exit(77)
end

local results = {}
local failures = 0
for _, project in ipairs(available) do
  local name = project.file:gsub("%.sb3$", "")
  local out_dir = temp_path("-" .. name)
  local sb3 = source .. "/" .. project.file
  local info = { project = project.file }

  local code, _, stderr = run(s2l, "decompile " .. quote(native(sb3)) ..
    " -o " .. quote(native(out_dir)) .. " --no-stdlib")
  info.decompile_status = code
  if code ~= 0 then
    info.error = stderr
  else
    local project_lua = out_dir .. "/project.lua"
    local text = read_file(project_lua)
    if not text then
      info.error = "missing project.lua"
    else
      info.lua_kb = math.floor(#text / 102.4) / 10
      local hits = check_emitted(text)
      info.dispatch_hits = hits
      if #hits > 0 then
        info.error = "non-native dispatch shim in output"
      else
        local lua_path = project_lua:gsub("\\", "/")
        local expression = "assert(loadfile('" .. lua_path .. "'))"
        local syntax_code, _, syntax_err = run(lua, '-e "' .. expression .. '"')
        info.syntax_status = syntax_code
        if syntax_code ~= 0 then
          info.error = syntax_err
        else
          local trace_code, stdout, trace_err = run(lua, "main.lua", {
            S2L_FRAMES = tostring(project.frames),
            S2L_TRACE = "1",
            S2L_SEED = "1",
            LUA_PATH = root .. "/stdlib/?.lua;" .. root .. "/stdlib/?/init.lua;;",
          }, out_dir)
          info.run_status = trace_code
          if trace_code ~= 0 then
            info.error = trace_err
          else
            local ok, problem = check_trace(stdout, project.frames)
            if not ok then
              info.error = problem
            else
              local last = nil
              for line in stdout:gmatch("[^\n]+") do
                if line:match("%S") then last = json_decode(line) end
              end
              info.targets = #last.targets
              info.clones = last.clones or 0
              local variables = 0
              for _, target in ipairs(last.targets) do
                for _ in pairs(target.variables or {}) do variables = variables + 1 end
              end
              info.variables = variables
              if info.targets < project.min_targets then
                info.error = string.format("only %d targets, expected %d",
                  info.targets, project.min_targets)
              end
            end
          end
        end
      end
    end
  end

  info.ok = info.error == nil
  if not info.ok then failures = failures + 1 end
  results[#results + 1] = info

  if options.json then
    print(string.format('{"project":"%s","ok":%s,"targets":%s,"variables":%s}',
      info.project, tostring(info.ok), tostring(info.targets or 0),
      tostring(info.variables or 0)))
  elseif info.ok then
    print(string.format("  ok  %s -> %s KB Lua, %d targets, %d vars",
      info.project, tostring(info.lua_kb or 0), info.targets or 0, info.variables or 0))
  else
    print("  FAIL " .. tostring(info.error))
  end

  os.execute((is_windows and 'rmdir /s /q "' or 'rm -rf "') .. native(out_dir) .. '"')
end

if failures > 0 then
  os.exit(1)
end
