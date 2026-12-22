-- Validate the committed fixture corpus against its manifest.
--
--   lua tests/fixtures/verify.lua [--s2l PATH]
--
-- The corpus is committed (see tests/fixtures/checksums.txt for the archive
-- hashes), so this validator replaces the old generator's output checks:
-- every scenario has its .sb3, its per-fixture
-- manifest agrees with the catalog, scripted-input fixtures have their
-- .inputs.json, and the C s2l can read every archive.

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

local function read_file(path)
  local handle = io.open(path, "rb")
  if not handle then return nil end
  local data = handle:read("*a") or ""
  handle:close()
  return data
end

local function temp_dir()
  local dir = os.getenv("TMPDIR") or os.getenv("TEMP") or os.getenv("TMP") or "/tmp"
  return (dir:gsub("[/\\]+$", ""))
end

local counter = 0
local process_token = (tostring({}):match("(%x+)$") or "0") .. "-" .. tostring(os.time()) .. "-" .. tostring(math.random(0, 0x7fffffff))
local function temp_path()
  counter = counter + 1
  local dir = temp_dir()
  local sep = dir:find("\\", 1, true) and "\\" or "/"
  return dir .. sep .. "s2l-fixture-" .. process_token .. "-" .. tostring(counter) .. ".tmp"
end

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

local function has_events(inputs)
  for _, key in ipairs({ "keys", "mouse", "clicks", "answers" }) do
    local events = inputs[key]
    if type(events) == "table" and #events > 0 then return true end
  end
  return false
end

local s2l = resolve_exe("bin/s2l")
local index = 1
while index <= #arg do
  if arg[index] == "--s2l" then
    index = index + 1
    s2l = resolve_exe(arg[index])
  else
    io.stderr:write("verify: unknown option " .. arg[index] .. "\n")
    os.exit(2)
  end
  index = index + 1
end

local manifest_text = read_file("tests/fixtures/manifest.json")
if not manifest_text then
  io.stderr:write("verify: cannot read tests/fixtures/manifest.json\n")
  os.exit(2)
end
local manifest = json_decode(manifest_text)
local scenarios = manifest.scenarios or {}
if #scenarios < 20 then
  io.stderr:write("verify: manifest has only " .. #scenarios .. " scenarios\n")
  os.exit(1)
end

local failures = 0
for _, scenario in ipairs(scenarios) do
  local name = scenario.name
  local problems = {}
  local sb3 = "tests/fixtures/generated/" .. name .. ".sb3"
  if not read_file(sb3) then
    problems[#problems + 1] = "missing " .. sb3
  end
  local fixture_manifest = read_file("tests/fixtures/generated/" .. name .. ".manifest.json")
  if not fixture_manifest then
    problems[#problems + 1] = "missing per-fixture manifest"
  else
    local ok, entry = pcall(json_decode, fixture_manifest)
    if not ok then
      problems[#problems + 1] = "invalid per-fixture manifest"
    else
      if entry.name ~= name then problems[#problems + 1] = "manifest name mismatch" end
      if entry.frames ~= scenario.frames then problems[#problems + 1] = "manifest frames mismatch" end
      if entry.seed ~= scenario.seed then problems[#problems + 1] = "manifest seed mismatch" end
      if entry.project_sha256 ~= scenario.project_sha256 then
        problems[#problems + 1] = "manifest sha256 mismatch"
      end
    end
  end
  if has_events(scenario.inputs or {}) then
    if not read_file("tests/fixtures/generated/" .. name .. ".inputs.json") then
      problems[#problems + 1] = "missing inputs.json"
    end
  end
  if #problems == 0 then
    local out_path = temp_path()
    local command = quote(native(s2l)) .. " sb3info " .. quote(native(sb3)) ..
      " > " .. quote(out_path) .. " 2>&1"
    local ok, _, code = os.execute(command)
    local output = read_file(out_path) or ""
    os.remove(out_path)
    if ok ~= true or code ~= 0 then
      problems[#problems + 1] = "s2l sb3info failed: " .. output
    elseif not output:match('"targets":%s*%d+') then
      problems[#problems + 1] = "sb3info output has no targets"
    end
  end
  if #problems > 0 then
    failures = failures + 1
    print("FAIL " .. name .. ": " .. table.concat(problems, "; "))
  else
    print("ok   " .. name)
  end
end

print(string.format("\n%d/%d fixtures valid", #scenarios - failures, #scenarios))
if failures > 0 then
  os.exit(1)
end
