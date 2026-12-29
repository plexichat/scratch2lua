-- Strict idiomatic-Lua acceptance gate for real Scratch projects.
--
--   lua tests/idiomatic_lua.lua [options]
--
-- Options:
--   --real DIR      core projects (default $S2L_REAL_DIR or ~/.capy/work/ref/real)
--   --breadth DIR   breadth projects (default ~/.capy/work/scra40/projects)
--   --dir DIR       use one directory for both real and breadth sets
--   --golden DIR    scan immediate project subdirectories of DIR without decompiling
--   --only a,b      select projects by sb3 file name (with or without .sb3)
--   --s2l PATH      s2l binary (default bin/s2l relative to the working directory)
--   --json          print one machine-readable JSON report object
--   --keep          keep the freshly decompiled output directory
--   --self-test     run scanner unit tests, then scan committed
--                   tests/c_decompiler/golden and tests/idiomatic_forms when present
--
-- Projects are every *.sb3 in --real and --breadth, deduplicated by normalized
-- path and sorted by file name. --golden scans each immediate subdirectory of
-- DIR that contains project.lua or main.lua as a project without decompiling.
-- Every project is freshly decompiled with:
--   s2l decompile <native sb3> -o <native temp out dir> --no-stdlib
-- Default optimization is -O3, matching tests/acceptance_real.lua.
--
-- Every emitted *.lua file may contain at most one exact header line
--   local <name> = require("scratch")
-- (idiomatic local name, leading/trailing whitespace and single/double quotes
-- tolerated) only before real code; main.lua may also carry local base = ...
-- and package.path = ... preamble lines before the header and at most one
-- local run = <name>.run bootstrap alias (unindented top-level only). Otherwise
-- files must contain zero member accesses on that local or on scratch/runtime
-- (scratch.*, runtime.*, scratch[...], bare scratch/runtime tokens), no
-- additional require("scratch") (including parenthesized, long-string and
-- concatenated forms), no dispatch VM shapes (vm.run, vm:run, vm["run"],
-- exec{op=, exec({op=, exec{["op"]=, opcode, blocks[, dispatch(...)) and no raw
-- indirect scratch access (package.loaded["scratch"], _G/_ENV scratch access,
-- rawget(_G, "scratch")). Comments and string literals are ignored while
-- scanning, including comments between tokens; table keys and function names
-- are not variable references.
--
-- Exit codes: 0 all clean, 1 any violation or decompile failure, 77 no
-- projects available (skip), 2 usage error.

local is_windows = package.config:sub(1, 1) == "\\"

local function native(path)
  if is_windows then return (path:gsub("/", "\\")) end
  return path
end

local function quote(text)
  if text:find(" ", 1, true) or text:find("\t", 1, true) then
    return '"' .. text .. '"'
  end
  return text
end

local function resolve_exe(path)
  local handle = io.open(path, "rb")
  if handle then handle:close(); return path end
  handle = io.open(path .. ".exe", "rb")
  if handle then handle:close(); return path .. ".exe" end
  return path
end

local function path_join(a, b)
  if a == "" then return b end
  local last = a:sub(-1)
  if last == "/" or last == "\\" then return a .. b end
  return a .. "/" .. b
end

local function file_exists(path)
  local handle = io.open(path, "rb")
  if handle then handle:close(); return true end
  return false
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

local function absolute_dir(dir)
  local path = tostring(dir or "."):gsub("\\", "/")
  local drive = path:match("^(%a:)/")
  local root = path:sub(1, 1) == "/"
  if drive then
    path = path:sub(4)
  elseif root then
    path = path:sub(2)
  else
    local cwd = current_dir():gsub("\\", "/")
    local cwd_drive = cwd:match("^(%a:)/")
    if cwd_drive then
      drive = cwd_drive
      cwd = cwd:sub(4)
    elseif cwd:sub(1, 1) == "/" then
      root = true
      cwd = cwd:sub(2)
    end
    if path == "" or path == "." then
      path = cwd
    else
      if path:sub(1, 2) == "./" then path = path:sub(3) end
      path = cwd .. "/" .. path
    end
  end
  local parts = {}
  for part in path:gmatch("[^/]+") do
    if part == "." then
    elseif part == ".." then
      if #parts > 0 and parts[#parts] ~= ".." then
        parts[#parts] = nil
      else
        parts[#parts + 1] = ".."
      end
    else
      parts[#parts + 1] = part
    end
  end
  local body = table.concat(parts, "/")
  if drive then return drive .. "/" .. body end
  if root then return "/" .. body end
  return body ~= "" and body or "."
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
  return dir .. sep .. "s2l-idiomatic-" .. process_token .. "-" .. tostring(counter) .. (suffix or "")
end

local function read_file(path)
  local handle = io.open(path, "rb")
  if not handle then return nil end
  local data = handle:read("*a") or ""
  handle:close()
  return data
end

local function trim(text)
  return (text or ""):gsub("^%s+", ""):gsub("%s+$", "")
end

local function failure_detail(stderr, stdout, code)
  local detail = trim(stderr)
  if detail == "" then detail = trim(stdout) end
  if detail == "" then return "exit code " .. tostring(code) end
  detail = detail:gsub("%s+", " ")
  if #detail > 400 then detail = detail:sub(1, 400) .. "..." end
  return detail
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

local function remove_dir(dir)
  if is_windows then
    os.execute('rmdir /s /q "' .. native(dir) .. '" >nul 2>nul')
  else
    os.execute('rm -rf "' .. native(dir) .. '" >/dev/null 2>&1')
  end
end

local script_path = (arg and arg[0]) or "tests/idiomatic_lua.lua"
local script_dir = script_path:match("^(.*)[/\\][^/\\]+$")
if not script_dir or script_dir == "" then script_dir = "." end
local scan = dofile(script_dir .. "/idiomatic_scan.lua")
local selftest = dofile(script_dir .. "/idiomatic_selftest.lua")

-- -- directory discovery ----------------------------------------------------

local function list_entries(dir, kind)
  if not io.popen then return nil, "io.popen unavailable" end
  local clean_dir = absolute_dir(dir)
  local command
  if kind == "sb3" then
    if is_windows then
      command = 'dir /b /a-d "' .. native(clean_dir) .. '\\*.sb3" 2>nul'
    else
      command = 'find "' .. clean_dir .. '" -maxdepth 1 -type f -name "*.sb3" 2>/dev/null'
    end
  else
    if is_windows then
      command = 'dir /b /ad "' .. native(clean_dir) .. '" 2>nul'
    else
      command = 'find "' .. clean_dir .. '" -mindepth 1 -maxdepth 1 -type d 2>/dev/null'
    end
  end
  local handle = io.popen(command, "r")
  if not handle then return nil, "cannot list directory " .. dir end
  local raw = {}
  while true do
    local line = handle:read("*l")
    if not line then break end
    line = line:gsub("\r$", "")
    if line ~= "" then raw[#raw + 1] = line end
  end
  handle:close()
  local clean_norm = clean_dir:gsub("\\", "/"):gsub("/+$", "")
  if clean_norm == "" then clean_norm = "/" end
  local prefix = clean_norm == "/" and "/" or (clean_norm:lower() .. "/")
  local marker = clean_norm == "/" and "/" or ("/" .. clean_norm:lower() .. "/")
  local entries = {}
  local seen = {}
  for _, line in ipairs(raw) do
    local norm = line:gsub("\\", "/")
    local lower = norm:lower()
    local rel
    if lower:sub(1, #prefix) == prefix then
      rel = norm:sub(#prefix + 1)
    else
      local at = lower:find(marker, 1, true)
      if at then
        rel = norm:sub(at + #marker)
      else
        rel = norm
      end
    end
    if rel ~= "" and not seen[rel] then
      seen[rel] = true
      entries[#entries + 1] = rel
    end
  end
  table.sort(entries)
  return entries
end

local function discover_sb3(dir, group, options, available, seen_paths)
  local files = list_entries(dir, "sb3")
  if not files then return end
  for _, file in ipairs(files) do
    local path = path_join(dir, file)
    if file_exists(path) then
      local base = file:gsub("%.sb3$", "")
      local wanted = true
      if options.only then
        wanted = options.only[file] == true or options.only[base] == true
      end
      if wanted then
        local key = native(path):gsub("\\", "/"):lower()
        if not seen_paths[key] then
          seen_paths[key] = true
          available[#available + 1] = { file = file, name = base, group = group, path = path }
        end
      end
    end
  end
end

local function discover_golden(dir, options)
  local available = {}
  local seen = {}
  local function add(name, path)
    local wanted = true
    if options.only then
      wanted = options.only[name] == true or options.only[name .. ".sb3"] == true
    end
    if wanted then
      local key = native(path):gsub("\\", "/"):lower()
      if not seen[key] then
        seen[key] = true
        available[#available + 1] = {
          file = name, name = name, group = "golden", path = path, golden = true,
        }
      end
    end
  end
  local subdirs = list_entries(dir, "dir")
  if subdirs then
    for _, name in ipairs(subdirs) do
      local path = path_join(dir, name)
      if file_exists(path_join(path, "project.lua")) or
          file_exists(path_join(path, "main.lua")) then
        add(name, path)
      end
    end
  end
  if #available == 0 and
      (file_exists(path_join(dir, "project.lua")) or file_exists(path_join(dir, "main.lua"))) then
    local name = dir:gsub("[/\\]+$", ""):match("([^/\\]+)$") or dir
    add(name, dir)
  end
  table.sort(available, function(a, b) return a.file < b.file end)
  return available
end

-- -- output helpers ---------------------------------------------------------

local ARRAY_MT = { __json_array = true }
local function json_array(t)
  return setmetatable(t or {}, ARRAY_MT)
end

local JSON_ESCAPES = {
  ['"'] = '\\"', ["\\"] = "\\\\", ["\b"] = "\\b", ["\f"] = "\\f",
  ["\n"] = "\\n", ["\r"] = "\\r", ["\t"] = "\\t",
}

local function json_escape(text)
  return '"' .. tostring(text):gsub('[%c\\"]', function(c)
    return JSON_ESCAPES[c] or string.format("\\u%04x", c:byte())
  end) .. '"'
end

local function json_encode(value)
  local kind = type(value)
  if kind == "nil" then return "null" end
  if kind == "boolean" then return value and "true" or "false" end
  if kind == "number" then
    if math.type(value) == "integer" then return string.format("%d", value) end
    return string.format("%.17g", value)
  end
  if kind == "string" then return json_escape(value) end
  if kind == "table" then
    local mt = getmetatable(value)
    if mt and mt.__json_array then
      local parts = {}
      for i = 1, #value do parts[i] = json_encode(value[i]) end
      return "[" .. table.concat(parts, ",") .. "]"
    end
    local keys = {}
    for key in pairs(value) do keys[#keys + 1] = key end
    table.sort(keys, function(a, b) return tostring(a) < tostring(b) end)
    local parts = {}
    for _, key in ipairs(keys) do
      parts[#parts + 1] = json_escape(tostring(key)) .. ":" .. json_encode(value[key])
    end
    return "{" .. table.concat(parts, ",") .. "}"
  end
  return "null"
end

local function sorted_entries(counts)
  local entries = {}
  for name, count in pairs(counts) do
    entries[#entries + 1] = { name = name, count = count, display = scan.display_name(name) }
  end
  table.sort(entries, function(a, b)
    if a.count ~= b.count then return a.count > b.count end
    if a.display ~= b.display then return a.display < b.display end
    return a.name < b.name
  end)
  return entries
end

local function print_file_breakdown(files_map)
  local paths = {}
  for rel in pairs(files_map) do paths[#paths + 1] = rel end
  table.sort(paths)
  for _, rel in ipairs(paths) do
    local entries = sorted_entries(files_map[rel])
    local parts = {}
    for _, entry in ipairs(entries) do
      parts[#parts + 1] = entry.display .. "=" .. tostring(entry.count)
    end
    print("  " .. rel .. ": " .. table.concat(parts, ", "))
  end
end

local function print_global_totals(total_projects, global_names)
  local entries = sorted_entries(global_names)
  print(string.format("scratch.* totals across %d projects:", total_projects))
  if #entries == 0 then
    print("  (none)")
    return
  end
  local width = 12
  for _, entry in ipairs(entries) do
    if #entry.display > width then width = #entry.display end
  end
  for _, entry in ipairs(entries) do
    print(string.format("  %-" .. tostring(width) .. "s  %d", entry.display, entry.count))
  end
end

-- -- main -------------------------------------------------------------------

local options = {
  real = nil,
  breadth = nil,
  dir = nil,
  golden = nil,
  only = nil,
  s2l = nil,
  json = false,
  keep = false,
  self_test = false,
}

local function usage_error(message)
  io.stderr:write("idiomatic_lua: " .. message .. "\n")
  os.exit(2)
end

local index = 1
while index <= #arg do
  local option = arg[index]
  if option == "--real" then
    index = index + 1
    if not arg[index] then usage_error("missing value for --real") end
    options.real = arg[index]
  elseif option == "--breadth" then
    index = index + 1
    if not arg[index] then usage_error("missing value for --breadth") end
    options.breadth = arg[index]
  elseif option == "--dir" then
    index = index + 1
    if not arg[index] then usage_error("missing value for --dir") end
    options.dir = arg[index]
  elseif option == "--golden" then
    index = index + 1
    if not arg[index] then usage_error("missing value for --golden") end
    options.golden = arg[index]
  elseif option == "--only" then
    index = index + 1
    if not arg[index] then usage_error("missing value for --only") end
    options.only = {}
    for token in arg[index]:gmatch("[^,]+") do
      token = token:gsub("^%s+", ""):gsub("%s+$", "")
      if token ~= "" then options.only[token] = true end
    end
  elseif option == "--s2l" then
    index = index + 1
    if not arg[index] then usage_error("missing value for --s2l") end
    options.s2l = arg[index]
  elseif option == "--json" then
    options.json = true
  elseif option == "--keep" then
    options.keep = true
  elseif option == "--self-test" then
    options.self_test = true
  else
    usage_error("unknown option " .. tostring(option))
  end
  index = index + 1
end

if options.self_test then
  local ok = selftest.run_self_test(scan, script_dir)
  os.exit(ok and 0 or 1)
end

local home = os.getenv("HOME") or os.getenv("USERPROFILE") or ""
local real_dir = options.real or os.getenv("S2L_REAL_DIR") or path_join(home, ".capy/work/ref/real")
local breadth_dir = options.breadth or path_join(home, ".capy/work/scra40/projects")
if options.dir then
  real_dir = options.dir
  breadth_dir = options.dir
end

local available = {}
if options.golden then
  available = discover_golden(options.golden, options)
else
  local seen_paths = {}
  discover_sb3(real_dir, "real", options, available, seen_paths)
  discover_sb3(breadth_dir, "breadth", options, available, seen_paths)
  table.sort(available, function(a, b)
    if a.file ~= b.file then return a.file < b.file end
    if a.group ~= b.group then return a.group < b.group end
    return a.path < b.path
  end)
end

if #available == 0 then
  local where = options.golden or real_dir
  if not options.golden and breadth_dir ~= real_dir then where = where .. " or " .. breadth_dir end
  io.stderr:write("skip: no idiomatic projects found in " .. where .. "\n")
  os.exit(77)
end

local root = current_dir()
local s2l = resolve_exe(options.s2l or path_join(root, "bin/s2l"))

local results = json_array({})
local failures_report = json_array({})
local global_names = {}
local clean_projects = 0
local failure_count = 0
local total_refs = 0
local total_files_scanned = 0
local total_files_with_refs = 0

for _, project in ipairs(available) do
  local out_dir
  local decompile_error = nil
  local decompile_status = 0
  if project.golden then
    out_dir = project.path
  else
    out_dir = temp_path("-" .. project.name)
    local code, stdout, stderr = run(s2l, "decompile " .. quote(native(project.path)) ..
      " -o " .. quote(native(out_dir)) .. " --no-stdlib")
    decompile_status = code
    if code ~= 0 then
      decompile_error = failure_detail(stderr, stdout, code)
    end
  end
  local info = {
    project = project.file,
    name = project.name,
    group = project.group,
    decompile_status = decompile_status,
    refs = 0,
    files_scanned = 0,
    files_with_refs = 0,
    names = {},
    files = {},
    ok = false,
  }
  if decompile_error then
    info.error = "decompile failed: " .. decompile_error
  else
    local scanned, scan_err = scan.scan_project(out_dir)
    if not scanned then
      info.error = "scan failed: " .. tostring(scan_err)
    else
      info.refs = scanned.refs
      info.files_scanned = scanned.files_scanned
      info.files_with_refs = scanned.files_with_refs
      info.names = scanned.names
      info.files = scanned.files
      info.ok = scanned.refs == 0
      total_refs = total_refs + scanned.refs
      total_files_scanned = total_files_scanned + scanned.files_scanned
      total_files_with_refs = total_files_with_refs + scanned.files_with_refs
      for name, count in pairs(scanned.names) do
        global_names[name] = (global_names[name] or 0) + count
      end
    end
  end

  if not info.ok then
    failure_count = failure_count + 1
    if decompile_error then
      failures_report[#failures_report + 1] = {
        project = project.file,
        reason = "decompile",
        error = decompile_error,
      }
    elseif info.error then
      failures_report[#failures_report + 1] = {
        project = project.file,
        reason = "scan",
        error = info.error,
      }
    else
      failures_report[#failures_report + 1] = {
        project = project.file,
        reason = "scratch",
        refs = info.refs,
        files = info.files_with_refs,
      }
    end
  else
    clean_projects = clean_projects + 1
  end
  results[#results + 1] = info

  if not options.json then
    if info.ok then
      print(string.format("ok   %s (0 scratch.* references)", project.file))
    elseif decompile_error then
      print(string.format("FAIL %s (decompile failed: %s)", project.file, decompile_error))
    elseif info.error then
      print(string.format("FAIL %s (%s)", project.file, info.error))
    else
      print(string.format("FAIL %s (%d scratch.* references in %d files)",
        project.file, info.refs, info.files_with_refs))
      print_file_breakdown(info.files)
      print(string.format("  total: %d scratch.* references in %d files",
        info.refs, info.files_with_refs))
    end
  end

  if not project.golden then
    if options.keep then
      io.stderr:write("idiomatic: kept " .. out_dir .. "\n")
    else
      remove_dir(out_dir)
    end
  end
end

local name_count = 0
for _ in pairs(global_names) do name_count = name_count + 1 end

if options.json then
  local report = {
    projects = results,
    totals_by_name = global_names,
    totals = {
      projects = #available,
      clean = clean_projects,
      refs = total_refs,
      files_scanned = total_files_scanned,
      files_with_refs = total_files_with_refs,
      names = name_count,
    },
    failures = failures_report,
  }
  print(json_encode(report))
else
  print_global_totals(#available, global_names)
  print(string.format("idiomatic: %d/%d projects clean, %d scratch.* references (%d names)",
    clean_projects, #available, total_refs, name_count))
end

if failure_count > 0 then os.exit(1) end
os.exit(0)
