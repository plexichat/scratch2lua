-- Byte-exact golden test for the C decompiler.
--
--   lua tests/c_decompiler/golden.lua [--s2l PATH] [--only NAME]
--
-- The golden directories under tests/c_decompiler/golden/ are the Python
-- oracle's output for the committed fixture corpus at -O0 and -O3.  The C
-- decompiler must reproduce them byte for byte; this is the parity record that
-- survives the Python tree.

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
  return dir .. sep .. "s2l-golden-" .. process_token .. "-" .. tostring(counter) .. (suffix or "")
end

local function read_file(path)
  local handle = io.open(path, "rb")
  if not handle then return nil end
  local data = handle:read("*a") or ""
  handle:close()
  return (data:gsub("\r\n", "\n"))
end

local function run(exe, args)
  local out_path = temp_path(".out")
  local err_path = temp_path(".err")
  local command = quote(native(exe)) .. " " .. args ..
    " > " .. quote(out_path) .. " 2> " .. quote(err_path)
  local ok, _, code = os.execute(command)
  local stdout = read_file(out_path) or ""
  local stderr = read_file(err_path) or ""
  os.remove(out_path)
  os.remove(err_path)
  if ok == true then code = 0
  elseif type(code) ~= "number" then code = 1 end
  return code, stdout, stderr
end

local function list_files(dir)
  local command
  if is_windows then
    command = 'dir /s /b /a-d "' .. native(dir) .. '"'
  else
    command = 'find "' .. dir .. '" -type f'
  end
  local handle = io.popen(command)
  local files = {}
  local prefix = is_windows and native(dir) or dir
  for line in handle:lines() do
    line = line:gsub("\r$", "")
    if line:sub(1, #prefix) == prefix then
      line = line:sub(#prefix + 1)
    end
    line = line:gsub("^[/\\]+", ""):gsub("\\", "/")
    if line ~= "" then files[#files + 1] = line end
  end
  handle:close()
  table.sort(files)
  return files
end

local function list_fixtures()
  local fixtures = {
    "tests/sb3_to_lua/fixtures/min.sb3",
    "tests/c_decompiler/fixtures/blank.sb3",
  }
  local handle
  if is_windows then
    handle = io.popen('dir /b "tests\\fixtures\\generated\\*.sb3"')
  else
    handle = io.popen("ls tests/fixtures/generated/*.sb3")
  end
  for line in handle:lines() do
    line = line:gsub("\r$", "")
    if line ~= "" then
      if is_windows and not line:find("[/\\]") then
        line = "tests/fixtures/generated/" .. line
      end
      fixtures[#fixtures + 1] = line
    end
  end
  handle:close()
  table.sort(fixtures)
  return fixtures
end

local options = {}
local index = 1
while index <= #arg do
  if arg[index] == "--s2l" then
    index = index + 1
    options.s2l = arg[index]
  elseif arg[index] == "--only" then
    index = index + 1
    options.only = arg[index]
  else
    io.stderr:write("golden: unknown option " .. arg[index] .. "\n")
    os.exit(2)
  end
  index = index + 1
end

local root = current_dir()
local s2l = resolve_exe(options.s2l or (root .. "/bin/s2l"))
local fixtures = list_fixtures()

local total = 0
local failures = 0
for _, fixture in ipairs(fixtures) do
  local name = fixture:match("([^/\\]+)%.sb3$") or fixture
  if not options.only or name == options.only then
    for _, opt in ipairs({ 0, 3 }) do
      total = total + 1
      local golden = root .. "/tests/c_decompiler/golden/" .. name .. "-O" .. opt
      local actual = temp_path("-" .. name .. "-O" .. opt)
      local problems = {}
      local code, _, stderr = run(s2l, "decompile " .. quote(native(fixture)) ..
        " -o " .. quote(native(actual)) .. " -O " .. opt .. " --no-stdlib")
      if code ~= 0 then
        problems[#problems + 1] = "decompile failed: " .. stderr
      else
        local expected_files = list_files(golden)
        local actual_files = list_files(actual)
        local expected_set, actual_set = {}, {}
        for _, file in ipairs(expected_files) do expected_set[file] = true end
        for _, file in ipairs(actual_files) do actual_set[file] = true end
        for _, file in ipairs(expected_files) do
          if not actual_set[file] then
            problems[#problems + 1] = "missing " .. file
          elseif read_file(golden .. "/" .. file) ~= read_file(actual .. "/" .. file) then
            problems[#problems + 1] = "different " .. file
          end
        end
        for _, file in ipairs(actual_files) do
          if not expected_set[file] then
            problems[#problems + 1] = "unexpected " .. file
          end
        end
      end
      if #problems == 0 then
        print("ok   " .. name .. " -O" .. opt)
      else
        failures = failures + 1
        print("FAIL " .. name .. " -O" .. opt)
        for _, problem in ipairs(problems) do print("  " .. problem) end
      end
      os.execute((is_windows and 'rmdir /s /q "' or 'rm -rf "') .. native(actual) .. '"')
    end
  end
end

print(string.format("\n%d/%d golden outputs matched", total - failures, total))
if failures > 0 then
  os.exit(1)
end
