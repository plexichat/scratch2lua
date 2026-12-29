-- Roundtrip harness: decompile every fixture with the C s2l, compile the
-- generated project back to a .sb3 with the C compiler, and run both .sb3
-- files under scratch-vm, comparing their traces.
--
--   lua tests/harness/roundtrip.lua [--fixtures DIR] [--manifest FILE]
--       [--only NAME] [--lua PATH] [--node PATH] [--s2l PATH] [--keep]
--
-- The roundtrip is lossy by design (block ids, ordering and asset packing are
-- not preserved), so the gate is behavioral: the original and the roundtrip
-- project must produce identical scratch-vm traces.  No Python is involved.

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

local function read_file(path)
  local handle = io.open(path, "rb")
  if not handle then return nil end
  local data = handle:read("*a") or ""
  handle:close()
  return (data:gsub("\r\n", "\n"))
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
  return dir .. sep .. "s2l-roundtrip-" .. process_token .. "-" .. tostring(counter) .. (suffix or "")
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

-- -- main -------------------------------------------------------------------

local options = {
  fixtures = "tests/fixtures/generated",
  manifest = "tests/fixtures/manifest.json",
  lua = nil,
  node = nil,
  s2l = nil,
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
  elseif option == "--lua" then
    index = index + 1
    options.lua = arg[index]
  elseif option == "--node" then
    index = index + 1
    options.node = arg[index]
  elseif option == "--s2l" then
    index = index + 1
    options.s2l = arg[index]
  elseif option == "--keep" then
    options.keep = true
  else
    io.stderr:write("roundtrip: unknown option " .. option .. "\n")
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
  io.stderr:write("roundtrip: cannot read " .. options.manifest .. "\n")
  os.exit(2)
end
-- -- minimal JSON decoder (same as differential.lua) -------------------------

local array_mt = { __array = true }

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
      pos = pos + 1
      if c == '"' then break end
      if c == "\\" then
        local esc = text:sub(pos, pos)
        pos = pos + 1
        if esc == "n" then out[#out + 1] = "\n"
        elseif esc == "t" then out[#out + 1] = "\t"
        elseif esc == "r" then out[#out + 1] = "\r"
        else out[#out + 1] = esc end
      else
        out[#out + 1] = c
      end
    end
    return table.concat(out)
  end
  local function parse_number()
    local start = pos
    while text:sub(pos, pos):match("[%-%+%.%d eE]") do pos = pos + 1 end
    return tonumber(text:sub(start, pos - 1)) or 0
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
        pos = pos + 1
        local value = parse_value()
        obj[key] = value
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
      " -o " .. quote(native(out_dir)))
    if code ~= 0 then
      ok = false
      message = "decompile failed: " .. stderr
    else
      local roundtrip_sb3 = temp_path("-" .. name .. "-rt.sb3")
      code, _, stderr = run(s2l,
        "compile " .. quote(native(out_dir .. "/project.lua")) ..
        " -o " .. quote(native(roundtrip_sb3)) .. " " ..
        quote(native(out_dir .. "/assets")),
        nil, out_dir)
      if code ~= 0 then
        ok = false
        message = "compile failed: " .. stderr
      elseif not read_file(roundtrip_sb3) then
        ok = false
        message = "compile produced no .sb3"
      else
        local sidecar = sb3:gsub("%.sb3$", ".inputs.json")
        local inputs_arg = read_file(sidecar) and (" --inputs " .. quote(native(sidecar))) or ""
        local clock_arg = clock_local and (" --clock-local " .. quote(clock_local)) or ""
        local ref_trace = temp_path("-" .. name .. "-orig.jsonl")
        local ref_code, _, ref_err = run(node,
          quote(native(root .. "/tests/harness/run_sb3.js")) .. " " ..
          quote(native(sb3)) .. " --frames " .. frames .. " --seed " .. seed ..
          " --trace " .. quote(native(ref_trace)) .. inputs_arg .. clock_arg .. " --quiet",
          node_path and { NODE_PATH = node_path } or nil)
        if ref_code ~= 0 then
          ok = false
          message = "reference run failed: " .. ref_err
        else
          local rt_trace = temp_path("-" .. name .. "-rt.jsonl")
          local rt_code, _, rt_err = run(node,
            quote(native(root .. "/tests/harness/run_sb3.js")) .. " " ..
            quote(native(roundtrip_sb3)) .. " --frames " .. frames .. " --seed " .. seed ..
            " --trace " .. quote(native(rt_trace)) .. inputs_arg .. clock_arg .. " --quiet",
            node_path and { NODE_PATH = node_path } or nil)
          if rt_code ~= 0 then
            ok = false
            message = "roundtrip run failed: " .. rt_err
          else
            local compare_code, compare_out, compare_err = run(lua,
              quote(native(root .. "/tests/harness/compare_traces.lua")) .. " " ..
              quote(native(ref_trace)) .. " " .. quote(native(rt_trace)) ..
              " --ignore-hidden-vars")
            if compare_code ~= 0 then
              ok = false
              message = (compare_err ~= "" and compare_err or compare_out)
            end
          end
          os.remove(rt_trace)
        end
        os.remove(ref_trace)
      end
      os.remove(roundtrip_sb3)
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

print(string.format("\n%d/%d roundtrips matched", total - failures, total))
if failures > 0 then
  os.exit(1)
end
