-- Strict idiomatic-Lua acceptance gate for real Scratch projects.
--
--   lua tests/idiomatic_lua.lua [options]
--
-- Options:
--   --real DIR      core projects (default $S2L_REAL_DIR or ~/.capy/work/ref/real)
--   --breadth DIR   breadth projects (default ~/.capy/work/scra40/projects)
--   --dir DIR       use one directory for both real and breadth sets
--   --only a,b      select projects by sb3 file name (with or without .sb3)
--   --s2l PATH      s2l binary (default bin/s2l relative to the working directory)
--   --json          print one machine-readable JSON report object
--   --keep          keep the freshly decompiled output directory
--   --self-test     run embedded scanner unit tests (needs no projects or s2l)
--
-- Every project is freshly decompiled with:
--   s2l decompile <native sb3> -o <native temp out dir> --no-stdlib
-- Default optimization is -O3, matching tests/acceptance_real.lua.
--
-- Every emitted *.lua file may contain at most one exact header line
--   local <name> = require("scratch")
-- (idiomatic local name, leading/trailing whitespace and single/double quotes
-- tolerated) and must otherwise contain zero member accesses on that local or
-- on scratch (scratch.*, runtime.*, scratch[...], bare scratch/runtime tokens)
-- and no additional require("scratch"). main.lua is the only exception: in
-- addition to its header it may bind local run = <name>.run once for the
-- runtime bootstrap. Comments and string literals are ignored while scanning.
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

-- -- scanner ----------------------------------------------------------------

-- Returns level and content start if text[pos..] opens a long bracket [=*[.
local function long_bracket_level(text, pos)
  if text:sub(pos, pos) ~= "[" then return nil end
  local j = pos + 1
  while text:sub(j, j) == "=" do j = j + 1 end
  if text:sub(j, j) == "[" then
    return j - pos - 1, j + 1
  end
  return nil
end

local function skip_short_string(text, pos, quote_char, length)
  while pos <= length do
    local ch = text:sub(pos, pos)
    if ch == "\\" then
      pos = pos + 2
    elseif ch == quote_char then
      return pos + 1
    else
      pos = pos + 1
    end
  end
  return length + 1
end

-- True when code at pos is require("scratch") / require 'scratch'.
local function require_scratch_at(text, pos)
  if pos > 1 and text:sub(pos - 1, pos - 1):match("[%w_]") then return false end
  if text:sub(pos, pos + 6) ~= "require" then return false end
  if text:sub(pos + 7, pos + 7):match("[%w_]") then return false end
  local j = pos + 7
  while text:sub(j, j):match("%s") do j = j + 1 end
  local parenthesized = false
  if text:sub(j, j) == "(" then
    parenthesized = true
    j = j + 1
    while text:sub(j, j):match("%s") do j = j + 1 end
  end
  local q = text:sub(j, j)
  if q ~= '"' and q ~= "'" then return false end
  local k = j + 1
  local chars = {}
  while true do
    local ch = text:sub(k, k)
    if ch == "" or ch == "\n" or ch == "\\" then return false end
    if ch == q then break end
    chars[#chars + 1] = ch
    k = k + 1
  end
  if table.concat(chars) ~= "scratch" then return false end
  if parenthesized then
    local m = k + 1
    while text:sub(m, m):match("%s") do m = m + 1 end
    if text:sub(m, m) ~= ")" then return false end
  end
  return true
end

local HEADER_PATTERN =
  "^%s*local%s+([A-Za-z_][A-Za-z0-9_]*)%s*=%s*require%s*%(%s*[\"']scratch[\"']%s*%)%s*$"

local function escape_pattern(text)
  return (text:gsub("[%^%$%(%)%%%.%[%]%*%+%-%?]", "%%%0"))
end

-- Removes at most one exact allowed header line and, for main.lua only, the
-- top-level run bootstrap alias. Extra headers remain in the text so they are
-- reported as violations.
local function strip_allowed_header(text, is_main)
  local lines = {}
  local used = false
  local header_local = nil
  local start = 1
  local length = #text
  while true do
    local nl = text:find("\n", start, true)
    local line
    if nl then line = text:sub(start, nl - 1) else line = text:sub(start) end
    local header_name = line:match(HEADER_PATTERN)
    if not used and header_name then
      used = true
      header_local = header_name
      lines[#lines + 1] = ""
    elseif is_main and header_local then
      local escaped = escape_pattern(header_local)
      local alias_pattern = "^%s*local%s+run%s*=%s*" .. escaped ..
        "%s*%.%s*run%s*$"
      if line:match(alias_pattern) then
        lines[#lines + 1] = ""
      else
        lines[#lines + 1] = line
      end
    else
      lines[#lines + 1] = line
    end
    if not nl then break end
    start = nl + 1
    if start > length + 1 then break end
  end
  return table.concat(lines, "\n"), header_local
end

-- Strips Lua comments and string literals, replacing strings with "S" so
-- bracket accesses like scratch["x"] keep their shape. Returns code and the
-- number of require("scratch") calls found in real code.
local function lex_code(text)
  local out = {}
  local require_count = 0
  local length = #text
  local i = 1
  local chunk_start = 1
  while i <= length do
    local p = text:find("[-'\"%[r]", i)
    if not p then break end
    local c = text:sub(p, p)
    if c == "-" and text:sub(p + 1, p + 1) == "-" then
      out[#out + 1] = text:sub(chunk_start, p - 1)
      local level, content_start = long_bracket_level(text, p + 2)
      if level then
        local close = "]" .. string.rep("=", level) .. "]"
        local found = text:find(close, content_start, true)
        i = found and (found + #close) or (length + 1)
      else
        local nl = text:find("\n", p + 2, true)
        i = nl or (length + 1)
      end
      out[#out + 1] = " "
      chunk_start = i
    elseif c == '"' or c == "'" then
      out[#out + 1] = text:sub(chunk_start, p - 1)
      i = skip_short_string(text, p + 1, c, length)
      out[#out + 1] = '"S"'
      chunk_start = i
    elseif c == "[" then
      local level, content_start = long_bracket_level(text, p)
      if level then
        out[#out + 1] = text:sub(chunk_start, p - 1)
        local close = "]" .. string.rep("=", level) .. "]"
        local found = text:find(close, content_start, true)
        i = found and (found + #close) or (length + 1)
        out[#out + 1] = '"S"'
        chunk_start = i
      else
        i = p + 1
      end
    elseif c == "r" then
      if text:sub(p, p + 6) == "require" then
        if require_scratch_at(text, p) then require_count = require_count + 1 end
        i = p + 7
      else
        i = p + 1
      end
    else
      i = p + 1
    end
  end
  if chunk_start <= length then
    out[#out + 1] = text:sub(chunk_start)
  end
  return table.concat(out), require_count
end

local function strip_member_access(code, token, add)
  local tlen = #token
  local out = {}
  local last = 1
  local pos = 1
  while true do
    local s = code:find(token, pos, true)
    if not s then break end
    local before = s > 1 and code:sub(s - 1, s - 1) or ""
    local after = code:sub(s + tlen, s + tlen)
    if not before:match("[%w_]") and not after:match("[%w_]") then
      local j = s + tlen
      while code:sub(j, j):match("%s") do j = j + 1 end
      local ch = code:sub(j, j)
      if ch == "." then
        local k = j + 1
        while code:sub(k, k):match("%s") do k = k + 1 end
        local name = code:match("^([A-Za-z_][A-Za-z0-9_]*)", k)
        if name then
          add(name)
          out[#out + 1] = code:sub(last, s - 1)
          last = k + #name
          pos = last
        else
          pos = s + tlen
        end
      elseif ch == "[" then
        add("[expr]")
        out[#out + 1] = code:sub(last, s - 1)
        last = j + 1
        pos = last
      else
        pos = s + tlen
      end
    else
      pos = s + tlen
    end
  end
  out[#out + 1] = code:sub(last)
  return table.concat(out)
end

-- Returns counts by scratch name and the total for one Lua source text.
local function scan_source(text, is_main)
  text = tostring(text):gsub("\r\n", "\n"):gsub("\r", "\n")
  local remaining, header_local = strip_allowed_header(text, is_main == true)
  local code, require_count = lex_code(remaining)
  local counts = {}
  local function add(name, amount)
    counts[name] = (counts[name] or 0) + (amount or 1)
  end
  if require_count > 0 then add('require("scratch")', require_count) end

  local tokens = { "scratch" }
  if header_local and header_local ~= "scratch" then
    tokens[#tokens + 1] = header_local
  end
  local residual = code
  for _, token in ipairs(tokens) do
    residual = strip_member_access(residual, token, add)
  end
  for _, token in ipairs(tokens) do
    local tlen = #token
    local rpos = 1
    while true do
      local s = residual:find(token, rpos, true)
      if not s then break end
      local before = s > 1 and residual:sub(s - 1, s - 1) or ""
      local after = residual:sub(s + tlen, s + tlen)
      if not before:match("[%w_]") and not after:match("[%w_]")
        and before ~= "." and before ~= ":" then
        add(token)
      end
      rpos = s + tlen
    end
  end

  local total = 0
  for _, count in pairs(counts) do total = total + count end
  return counts, total
end

local function display_name(name)
  if name == 'require("scratch")' then return 'require("scratch")' end
  if name == "[expr]" then return "scratch[expr]" end
  if name == "scratch" or name == "runtime" then return name end
  return "scratch." .. name
end

-- -- self-test --------------------------------------------------------------

local SELF_TESTS = {
  { label = "header-only file is clean",
    source = 'local scratch = require("scratch")\n', expected = {} },
  { label = "CRLF, whitespace, single quotes and blank lines around header",
    source = "\r\n  local scratch = require('scratch')  \r\n\r\nlocal x = 1 + 2\r\n", expected = {} },
  { label = "member accesses counted by first identifier",
    source = table.concat({
      'local scratch = require("scratch")', 'local a = scratch.num(1)',
      'local b = scratch.eq(a, a)', 'local c = scratch.join("a", "b")',
      'local d = scratch.stage', 'local e = scratch.yield()',
      'local f = scratch.list_add({}, 1)', 'local g = scratch.list_add({}, 2)',
      'local h = scratch.list_delete({}, 1)',
    }, "\n"),
    expected = { num = 1, eq = 1, join = 1, stage = 1, yield = 1,
      list_add = 2, list_delete = 1 } },
  { label = "scratch.stage.vars counts under stage only",
    source = 'local scratch = require("scratch")\nlocal score = scratch.stage.vars["score"]\n',
    expected = { stage = 1 } },
  { label = "bracket access and bare scratch flagged",
    source = 'local scratch = require("scratch")\nlocal a = scratch["x"]\nlocal b = scratch [1]\nprint(scratch)\nlocal c = scratch\n',
    expected = { ["[expr]"] = 2, scratch = 2 } },
  { label = "aliased require is a require violation",
    source = 'local scratch = require("scratch")\nlocal sc = require("scratch")\n',
    expected = { ['require("scratch")'] = 1 } },
  { label = "require('scratch').run counts under require",
    source = 'local x = require("scratch").run\n',
    expected = { ['require("scratch")'] = 1 } },
  { label = "duplicate header flagged",
    source = 'local scratch = require("scratch")\nlocal scratch = require("scratch")\n',
    expected = { ['require("scratch")'] = 1, scratch = 1 } },
  { label = "comments and string literals ignored",
    source = table.concat({
      'local scratch = require("scratch")',
      '-- scratch.num(1) require("scratch")',
      '--[[', '  scratch.eq(1, 2)', '  scratch.stage',
      '  require("scratch")', ']]',
      '--[==[ scratch.yield() require("scratch") ]==]',
      'local s = "scratch.num(1)"', "local t = 'scratch.stage.vars'",
      'local u = [[scratch.join("a", "b")]]', 'local v = [=[ scratch["x"] ]=]',
      'local w = "require(\\"scratch\\")"',
    }, "\n"), expected = {} },
  { label = "header with trailing comment is not an allowed header",
    source = 'local scratch = require("scratch") -- header\n',
    expected = { ['require("scratch")'] = 1, scratch = 1 } },
  { label = "similar identifiers are not scratch",
    source = 'local my_scratch = {}\nlocal a = my_scratch.num(1)\nlocal b = scratchy.stage\nlocal c = obj.scratch\n',
    expected = {} },
  { label = "comment between tokens still exposes access",
    source = 'local scratch = require("scratch")\nlocal a = scratch --[[member]] .num(1)\n',
    expected = { num = 1 } },
  { label = "runtime header is allowed and pure Lua helpers pass",
    source = 'local runtime = require("scratch")\nlocal function to_number(v) return v + 0 end\nlocal function lt(a, b) return to_number(a) < to_number(b) end\n',
    expected = {} },
  { label = "runtime member accesses count like scratch names",
    source = 'local runtime = require("scratch")\nlocal a = runtime.num(1)\nlocal b = runtime.stage.vars.x\nlocal c = runtime["x"]\nprint(runtime)\n',
    expected = { num = 1, stage = 1, ["[expr]"] = 1, runtime = 1 } },
  { label = "literal scratch use fails even with runtime header",
    source = 'local runtime = require("scratch")\nlocal a = scratch.num(1)\n',
    expected = { num = 1 } },
  { label = "main.lua bootstrap alias is allowed",
    main = true,
    source = 'local runtime = require("scratch")\nlocal run = runtime.run\nrun(project, opts)\n',
    expected = {} },
  { label = "bootstrap alias outside main.lua is flagged",
    source = 'local runtime = require("scratch")\nlocal run = runtime.run\nrun(project, opts)\n',
    expected = { run = 1 } },
  { label = "direct runtime.run in main.lua is flagged",
    main = true,
    source = 'local runtime = require("scratch")\nruntime.run(project, opts)\n',
    expected = { run = 1 } },
}

local function run_self_test()
  local problems = {}
  for _, case in ipairs(SELF_TESTS) do
    local ok, counts, total = pcall(scan_source, case.source, case.main == true)
    if not ok then
      problems[#problems + 1] = case.label .. ": scanner error: " .. tostring(counts)
    else
      local expected_total = 0
      for _, count in pairs(case.expected) do expected_total = expected_total + count end
      local mismatch = nil
      if total ~= expected_total then
        mismatch = string.format("total expected %d got %d", expected_total, total)
      else
        local expected_names = {}
        for name, count in pairs(case.expected) do
          expected_names[name] = true
          if counts[name] ~= count then
            mismatch = string.format("%s expected %d got %s", name, count,
              tostring(counts[name] or 0))
            break
          end
        end
        if not mismatch then
          for name, count in pairs(counts) do
            if not expected_names[name] then
              mismatch = string.format("unexpected %s=%d", tostring(name), count)
              break
            end
          end
        end
      end
      if mismatch then
        local actual = {}
        for name, count in pairs(counts) do
          actual[#actual + 1] = tostring(name) .. "=" .. tostring(count)
        end
        table.sort(actual)
        problems[#problems + 1] = string.format("%s: %s (got [%s])",
          case.label, mismatch, table.concat(actual, ", "))
      end
    end
  end
  if #problems == 0 then
    print("idiomatic self-test ok")
    return true
  end
  for _, problem in ipairs(problems) do
    print("FAIL " .. problem)
  end
  print(string.format("idiomatic self-test FAILED (%d/%d cases)", #problems, #SELF_TESTS))
  return false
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
    entries[#entries + 1] = { name = name, count = count, display = display_name(name) }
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

-- -- output directory scan --------------------------------------------------

local function list_lua_files(dir)
  if not io.popen then return nil, "io.popen unavailable" end
  local clean_dir = dir:gsub("[/\\]+$", "")
  if clean_dir == "" then clean_dir = dir end
  local command
  if is_windows then
    command = 'dir /b /s /a-d "' .. native(clean_dir) .. '\\*.lua" 2>nul'
  else
    command = 'find "' .. clean_dir .. '" -type f -name "*.lua" 2>/dev/null'
  end
  local handle = io.popen(command, "r")
  if not handle then return nil, "cannot list output directory " .. dir end
  local raw = {}
  while true do
    local line = handle:read("*l")
    if not line then break end
    line = line:gsub("\r$", "")
    if line ~= "" then raw[#raw + 1] = line end
  end
  handle:close()
  local prefix = clean_dir:gsub("\\", "/"):gsub("/+$", ""):lower() .. "/"
  local files = {}
  local seen = {}
  for _, line in ipairs(raw) do
    local norm = line:gsub("\\", "/")
    local rel
    if norm:sub(1, #prefix):lower() == prefix then
      rel = norm:sub(#prefix + 1)
    else
      rel = norm
    end
    if rel ~= "" and not seen[rel] then
      seen[rel] = true
      files[#files + 1] = rel
    end
  end
  table.sort(files)
  return files
end

local function scan_project(out_dir)
  local files, err = list_lua_files(out_dir)
  if not files then return nil, err end
  local files_map = {}
  local names = {}
  local refs = 0
  local files_with_refs = 0
  for _, rel in ipairs(files) do
    local text = read_file(native(path_join(out_dir, rel)))
    if not text then return nil, "cannot read " .. rel end
    local counts, file_total = scan_source(text, rel == "main.lua")
    if file_total > 0 then
      files_map[rel] = counts
      files_with_refs = files_with_refs + 1
      refs = refs + file_total
      for name, count in pairs(counts) do
        names[name] = (names[name] or 0) + count
      end
    end
  end
  return {
    files_scanned = #files,
    files_with_refs = files_with_refs,
    files = files_map,
    names = names,
    refs = refs,
  }
end

-- -- main -------------------------------------------------------------------

local options = {
  real = nil,
  breadth = nil,
  dir = nil,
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
  local ok = run_self_test()
  os.exit(ok and 0 or 1)
end

local home = os.getenv("HOME") or os.getenv("USERPROFILE") or ""
local real_dir = options.real or os.getenv("S2L_REAL_DIR") or path_join(home, ".capy/work/ref/real")
local breadth_dir = options.breadth or path_join(home, ".capy/work/scra40/projects")
if options.dir then
  real_dir = options.dir
  breadth_dir = options.dir
end

local CORE_PROJECTS = {
  "blank.sb3",
  "game2048.sb3",
  "physics.sb3",
  "mast3d.sb3",
}

local BREADTH_PROJECTS = {
  "paint-with-gobo.sb3",
  "raycaster.sb3",
  "music-maker.sb3",
  "pen-platformer.sb3",
  "frog-clicker.sb3",
  "dodge-the-stars.sb3",
  "jupiter.sb3",
  "paper-minecraft.sb3",
}

local available = {}
local seen_paths = {}
local function add_projects(files, dir, group)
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

add_projects(CORE_PROJECTS, real_dir, "real")
add_projects(BREADTH_PROJECTS, breadth_dir, "breadth")

if #available == 0 then
  local where = real_dir
  if breadth_dir ~= real_dir then where = where .. " or " .. breadth_dir end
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
  local out_dir = temp_path("-" .. project.name)
  local code, stdout, stderr = run(s2l, "decompile " .. quote(native(project.path)) ..
    " -o " .. quote(native(out_dir)) .. " --no-stdlib")
  local info = {
    project = project.file,
    name = project.name,
    group = project.group,
    decompile_status = code,
    refs = 0,
    files_scanned = 0,
    files_with_refs = 0,
    names = {},
    files = {},
    ok = false,
  }
  local decompile_error = nil
  if code ~= 0 then
    decompile_error = failure_detail(stderr, stdout, code)
    info.error = "decompile failed: " .. decompile_error
  else
    local scanned, scan_err = scan_project(out_dir)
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

  if options.keep then
    io.stderr:write("idiomatic: kept " .. out_dir .. "\n")
  else
    remove_dir(out_dir)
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
