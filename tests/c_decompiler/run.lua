-- Layout tests for the C decompiler.
--
--   lua tests/c_decompiler/run.lua [--s2l PATH] [--only NAME]
--
-- Checks the normative layout from docs/SPEC.md 3.7-3.9 against the C
-- emitter: one file per sprite, the stage in stage.lua, a small project.lua,
-- no generated script over 1000 lines, assets grouped by target, and the same
-- input always producing the same files.  The fixture corpus is committed, so
-- this driver needs no Python.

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
  return dir .. sep .. "s2l-layout-" .. process_token .. "-" .. tostring(counter) .. (suffix or "")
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

local BANNED = {
  { "vm.run", "vm%s*%.%s*run" },
  { "opcode", "opcode" },
  { "block table", "blocks?%s*%[" },
  { "dispatch function", "dispatch%w*%s*%(" },
  { "callback repeat", "scratch%.repeat_%s*%(" },
  { "callback forever", "scratch%.forever%s*%(" },
  { "callback repeat_until", "scratch%.repeat_until%s*%(" },
}

local function check_emitted(text)
  local hits = {}
  for _, entry in ipairs(BANNED) do
    if text:find(entry[2]) then hits[#hits + 1] = entry[1] end
  end
  return hits
end

local function line_count(text)
  local count = 0
  for _ in text:gmatch("\n") do count = count + 1 end
  if #text > 0 and text:sub(-1) ~= "\n" then count = count + 1 end
  return count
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
    io.stderr:write("run: unknown option " .. arg[index] .. "\n")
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
    total = total + 1
    local first = temp_path("-" .. name .. "-a")
    local second = temp_path("-" .. name .. "-b")
    local problems = {}

    local code, _, stderr = run(s2l, "decompile " .. quote(native(fixture)) ..
      " -o " .. quote(native(first)) .. " -O 3 --no-stdlib")
    if code ~= 0 then
      problems[#problems + 1] = "decompile failed: " .. stderr
    else
      local code2, _, stderr2 = run(s2l, "decompile " .. quote(native(fixture)) ..
        " -o " .. quote(native(second)) .. " -O 3 --no-stdlib")
      if code2 ~= 0 then
        problems[#problems + 1] = "second decompile failed: " .. stderr2
      else
        local left = list_files(first)
        local right = list_files(second)
        if table.concat(left, "\n") ~= table.concat(right, "\n") then
          problems[#problems + 1] = "file list is not deterministic"
        else
          for _, file in ipairs(left) do
            if read_file(first .. "/" .. file) ~= read_file(second .. "/" .. file) then
              problems[#problems + 1] = "not deterministic: " .. file
              break
            end
          end
        end

        local files = {}
        for _, file in ipairs(left) do files[file] = true end
        for _, required in ipairs({ "project.lua", "main.lua", "stage.lua" }) do
          if not files[required] then
            problems[#problems + 1] = "missing " .. required
          end
        end

        local project = read_file(first .. "/project.lua") or ""
        if not project:find('require("stage")', 1, true) then
          problems[#problems + 1] = "project.lua does not require stage"
        end
        local has_sprite = false
        for file in pairs(files) do
          if file:match("^sprites/") then has_sprite = true end
        end
        if has_sprite and not project:find('require("sprites.', 1, true) then
          problems[#problems + 1] = "project.lua does not require sprites"
        end
        local main = read_file(first .. "/main.lua") or ""
        if not main:find('require("project")', 1, true) then
          problems[#problems + 1] = "main.lua does not require project"
        end

        local has_assets = false
        for file in pairs(files) do
          if file:match("^assets/") then has_assets = true end
        end
        if has_assets then
          local grouped = false
          for file in pairs(files) do
            if file:match("^assets/[^/]+/") then grouped = true end
          end
          if not grouped then
            problems[#problems + 1] = "assets are not grouped by target"
          end
        end

        for _, file in ipairs(left) do
          if file:match("%.lua$") and not file:match("^data/") then
            local text = read_file(first .. "/" .. file) or ""
            if line_count(text) > 1000 then
              problems[#problems + 1] = file .. " is over 1000 lines"
            end
            local hits = check_emitted(text)
            if #hits > 0 then
              problems[#problems + 1] = file .. " has " .. table.concat(hits, ", ")
            end
            -- A list holds at most 200,000 items; table.insert must be guarded.
            if text:find("table.insert(", 1, true) and
                not text:find("then table.insert(", 1, true) then
              problems[#problems + 1] = file .. " has an unguarded list insert"
            end
          end
        end
      end
    end

    if #problems == 0 then
      print("ok   " .. name)
    else
      failures = failures + 1
      print("FAIL " .. name)
      for _, problem in ipairs(problems) do print("  " .. problem) end
    end

    os.execute((is_windows and 'rmdir /s /q "' or 'rm -rf "') .. native(first) .. '"')
    os.execute((is_windows and 'rmdir /s /q "' or 'rm -rf "') .. native(second) .. '"')
  end
end

local with_dir = temp_path("-stdlib")
local without_dir = temp_path("-nostdlib")
local regressions = {}
local code = run(s2l, "decompile " .. quote(native("tests/c_decompiler/fixtures/blank.sb3")) ..
  " -o " .. quote(native(with_dir)))
if code ~= 0 then
  regressions[#regressions + 1] = "decompile failed"
elseif not read_file(with_dir .. "/stdlib/scratch.lua") then
  regressions[#regressions + 1] = "stdlib/scratch.lua was not copied into the output"
end
local code2 = run(s2l, "decompile " .. quote(native("tests/c_decompiler/fixtures/blank.sb3")) ..
  " -o " .. quote(native(without_dir)) .. " --no-stdlib")
if code2 ~= 0 then
  regressions[#regressions + 1] = "decompile --no-stdlib failed"
elseif read_file(without_dir .. "/stdlib/scratch.lua") then
  regressions[#regressions + 1] = "--no-stdlib still copied stdlib/"
end
total = total + 1
if #regressions == 0 then
  print("ok   stdlib copy")
else
  failures = failures + 1
  print("FAIL stdlib copy")
  for _, problem in ipairs(regressions) do print("  " .. problem) end
end
os.execute((is_windows and 'rmdir /s /q "' or 'rm -rf "') .. native(with_dir) .. '"')
os.execute((is_windows and 'rmdir /s /q "' or 'rm -rf "') .. native(without_dir) .. '"')

local show_hide_sb3 = temp_path("-showhide.sb3")
local show_hide_dir = temp_path("-showhide")
local show_hide_problems = {}
local compile_code, _, compile_err = run(s2l, "compile " ..
  quote(native("tests/lua_to_sb3/fixtures/show_hide.lua")) .. " -o " ..
  quote(native(show_hide_sb3)))
if compile_code ~= 0 then
  show_hide_problems[#show_hide_problems + 1] = "compile failed: " .. compile_err
else
  local dec_code, _, dec_err = run(s2l, "decompile " ..
    quote(native(show_hide_sb3)) .. " -o " .. quote(native(show_hide_dir)) .. " --no-stdlib")
  if dec_code ~= 0 then
    show_hide_problems[#show_hide_problems + 1] = "decompile failed: " .. dec_err
  else
    local stage = read_file(show_hide_dir .. "/stage.lua") or ""
    local viewer = read_file(show_hide_dir .. "/sprites/Viewer.lua") or ""
    local shadower = read_file(show_hide_dir .. "/sprites/Shadower.lua") or ""
    local project_lua = read_file(show_hide_dir .. "/project.lua") or ""
    for _, expected in ipairs({
      { stage, 'stage:show_variable("score")' },
      { stage, 'stage:hide_variable("score")' },
      { stage, 'stage:show_list("log")' },
      { stage, 'stage:hide_list("log")' },
      { viewer, 'self:show_variable("local_score")' },
      { viewer, 'self:hide_variable("local_score")' },
      { viewer, 'self:show_list("items")' },
      { viewer, 'self:hide_list("items")' },
      { shadower, 'self:show_variable("score")' },
      { shadower, 'self:show_variable("score", "global")' },
      { shadower, 'self:hide_variable("score")' },
      { shadower, 'self:hide_variable("score", "global")' },
      { project_lua, 'key = "x$2"' },
    }) do
      if not expected[1]:find(expected[2], 1, true) then
        show_hide_problems[#show_hide_problems + 1] = "missing " .. expected[2]
      end
    end
    if project_lua:find('key = "score"', 1, true) then
      show_hide_problems[#show_hide_problems + 1] = 'unexpected monitor key = "score"'
    end
  end
end
os.remove(show_hide_sb3)
os.execute((is_windows and 'rmdir /s /q "' or 'rm -rf "') .. native(show_hide_dir) .. '"')
total = total + 1
if #show_hide_problems == 0 then
  print("ok   show/hide emission")
else
  failures = failures + 1
  print("FAIL show/hide emission")
  for _, problem in ipairs(show_hide_problems) do print("  " .. problem) end
end

local metadata_problems = {}
local metadata_cases = {
  {
    name = "project_metadata",
    fixture = "tests/lua_to_sb3/fixtures/project_metadata.lua",
    checks = {
      { "project.lua", 'extensions = { "music", "pen" }' },
      { "project.lua", 'agent = "Mozilla/5.0 test"' },
      { "stage.lua", 'video_transparency = 25' },
      { "stage.lua", 'video_state = "on-flipped"' },
      { "stage.lua", 'text_to_speech_language = "en"' },
      { "stage.lua", 'comment_meta = {' },
      { "stage.lua", 'x = 11, y = 22, width = 240, height = 90, minimized = true' },
      { "sprites/Commented.lua", 'x = 12, y = 34, width = 250, height = 80, minimized = true' },
    },
  },
  {
    name = "monitor_metadata",
    fixture = "tests/lua_to_sb3/fixtures/monitor_metadata.lua",
    checks = {
      { "project.lua", 'value = 42' },
      { "project.lua", 'value = "hi"' },
      { "project.lua", 'value = { "a", "b" }' },
      { "project.lua", 'value = ""' },
      { "project.lua", 'value = "no"' },
      { "project.lua", 'key = "x$2"' },
      { "project.lua", 'sprite_name = "Runner"' },
    },
  },
  {
    name = "monitor_source_ids",
    fixture = "tests/lua_to_sb3/fixtures/monitor_source_ids.lua",
    checks = {
      { "project.lua", 'key = "x"' },
      { "project.lua", 'key = "items"' },
      { "sprites/B.lua", 'variable_ids = {' },
      { "sprites/B.lua", '["x"] = "var_3"' },
      { "sprites/B.lua", 'list_ids = {' },
      { "sprites/B.lua", '["items"] = "list_1"' },
    },
  },
  {
    name = "sound_format",
    fixture = "tests/lua_to_sb3/fixtures/sound_format.lua",
    checks = {
      { "stage.lua", 'format = "adpcm"' },
    },
    absences = {
      { "stage.lua", 'format = "wav"' },
      { "stage.lua", 'format = ""' },
    },
  },
  {
    name = "comment_multiline",
    fixture = "tests/lua_to_sb3/fixtures/comment_multiline.lua",
    checks = {
      { "stage.lua", '--[[First line' },
      { "stage.lua", 'Second line]]' },
      { "stage.lua", 'text = "First line\\nSecond line"' },
      { "stage.lua", 'text = "", x = 30' },
    },
  },
}
for _, case in ipairs(metadata_cases) do
  local sb3 = temp_path("-meta-" .. case.name .. ".sb3")
  local dir = temp_path("-meta-" .. case.name)
  local rt_sb3 = temp_path("-meta-" .. case.name .. "-rt.sb3")
  local code, _, err = run(s2l, "compile " .. quote(native(case.fixture)) ..
    " -o " .. quote(native(sb3)))
  if code ~= 0 then
    metadata_problems[#metadata_problems + 1] = case.name .. ": compile failed: " .. err
  else
    code, _, err = run(s2l, "decompile " .. quote(native(sb3)) .. " -o " ..
      quote(native(dir)) .. " --no-stdlib")
    if code ~= 0 then
      metadata_problems[#metadata_problems + 1] = case.name .. ": decompile failed: " .. err
    else
      for _, check in ipairs(case.checks or {}) do
        local text = read_file(dir .. "/" .. check[1]) or ""
        if not text:find(check[2], 1, true) then
          metadata_problems[#metadata_problems + 1] = case.name .. ": missing " ..
            check[1] .. " " .. check[2]
        end
      end
      for _, check in ipairs(case.absences or {}) do
        local text = read_file(dir .. "/" .. check[1]) or ""
        if text:find(check[2], 1, true) then
          metadata_problems[#metadata_problems + 1] = case.name .. ": unexpected " ..
            check[1] .. " " .. check[2]
        end
      end
      code, _, err = run(s2l, "compile " .. quote(native(dir .. "/project.lua")) ..
        " -o " .. quote(native(rt_sb3)) .. " " .. quote(native(dir .. "/assets")))
      if code ~= 0 then
        metadata_problems[#metadata_problems + 1] = case.name .. ": reverse compile failed: " .. err
      elseif not read_file(rt_sb3) then
        metadata_problems[#metadata_problems + 1] = case.name .. ": reverse compile produced no .sb3"
      end
    end
  end
  os.remove(sb3)
  os.remove(rt_sb3)
  os.execute((is_windows and 'rmdir /s /q "' or 'rm -rf "') .. native(dir) .. '"')
end
total = total + 1
if #metadata_problems == 0 then
  print("ok   metadata emission")
else
  failures = failures + 1
  print("FAIL metadata emission")
  for _, problem in ipairs(metadata_problems) do print("  " .. problem) end
end

local alias_dir = temp_path("-helperlocals")
local alias_sb3 = temp_path("-helperlocals.sb3")
local alias_problems = {}
local alias_code, _, alias_err = run(s2l, "decompile " ..
  quote(native("tests/projects/physics.sb3")) .. " -o " ..
  quote(native(alias_dir)) .. " --no-stdlib")
if alias_code ~= 0 then
  alias_problems[#alias_problems + 1] = "decompile failed: " .. alias_err
else
  local alias_text = {}
  for _, file in ipairs(list_files(alias_dir)) do
    if file:sub(-4) == ".lua" then
      alias_text[#alias_text + 1] = read_file(alias_dir .. "/" .. file) or ""
    end
  end
  local joined = table.concat(alias_text, "\n")
  if not joined:find("local nan_zero = helpers.nan_zero", 1, true) then
    alias_problems[#alias_problems + 1] = "missing module helper alias"
  end
  if not joined:find("local nan_zero = nan_zero", 1, true) then
    alias_problems[#alias_problems + 1] = "missing function-local helper alias"
  end
  if not joined:find("local runtime = require(\"scratch\")", 1, true) then
    alias_problems[#alias_problems + 1] = "missing scratch require header"
  end
  local compile_code, _, compile_err = run(s2l, "compile " ..
    quote(native(alias_dir .. "/project.lua")) .. " -o " .. quote(native(alias_sb3)) ..
    " " .. quote(native(alias_dir .. "/assets")))
  if compile_code ~= 0 then
    alias_problems[#alias_problems + 1] = "reverse compile failed: " .. compile_err
  elseif not read_file(alias_sb3) then
    alias_problems[#alias_problems + 1] = "reverse compile produced no .sb3"
  end
end
os.remove(alias_sb3)
os.execute((is_windows and 'rmdir /s /q "' or 'rm -rf "') .. native(alias_dir) .. '"')
total = total + 1
if #alias_problems == 0 then
  print("ok   function-local helper aliases")
else
  failures = failures + 1
  print("FAIL function-local helper aliases")
  for _, problem in ipairs(alias_problems) do print("  " .. problem) end
end

print(string.format("\n%d/%d layouts valid", total - failures, total))
if failures > 0 then
  os.exit(1)
end
