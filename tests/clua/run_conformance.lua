-- Run every tests/clua/conformance/*.lua under stock Lua 5.4 and slc.
--
--   LUA_REF=/path/to/lua5.4 SLC=/path/to/slc \
--     lua tests/clua/run_conformance.lua tests/clua/conformance/*.lua
--
-- The runner compares stdout and exit status.  It is deliberately plain Lua
-- 5.4 so the conformance job never needs Python.

local ref = os.getenv("LUA_REF")
local slc = os.getenv("SLC") or "c/bin/slc"
local filter = os.getenv("FILTER")

if not ref or ref == "" then
  io.stderr:write("run_conformance: set LUA_REF to a Lua 5.4 interpreter\n")
  os.exit(2)
end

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

ref = resolve_exe(ref)
slc = resolve_exe(slc)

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
  return dir .. sep .. "s2l-conformance-" .. process_token .. "-" .. tostring(counter) .. ".tmp"
end

local function read_file(path)
  local handle = io.open(path, "rb")
  if not handle then return nil end
  local data = handle:read("*a") or ""
  handle:close()
  return (data:gsub("\r\n", "\n"))
end

local function run(exe, args)
  local out_path = temp_path()
  local err_path = temp_path()
  local command = quote(native(exe)) .. " " .. args ..
    " > " .. quote(out_path) .. " 2> " .. quote(err_path)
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
  if stdout == nil then
    return nil, "", "cannot capture stdout for " .. command
  end
  return code, stdout, stderr or ""
end

local function first_difference(left, right)
  local a = {}
  local b = {}
  for line in (left .. "\n"):gmatch("(.-)\n") do a[#a + 1] = line end
  for line in (right .. "\n"):gmatch("(.-)\n") do b[#b + 1] = line end
  local limit = math.max(#a, #b)
  for index = 1, limit do
    if a[index] ~= b[index] then
      return index, a[index] or "<missing>", b[index] or "<missing>"
    end
  end
  return nil
end

local total = 0
local failures = 0
for index = 1, #arg do
  local path = arg[index]
  if not filter or path:find(filter, 1, true) then
    total = total + 1
    local ref_code, ref_out, ref_err = run(ref, quote(native(path)))
    local slc_code, slc_out, slc_err = run(slc, "exec " .. quote(native(path)))
    if ref_code == nil or slc_code == nil then
      failures = failures + 1
      print("ERROR " .. path)
      print("  " .. tostring(ref_err ~= "" and ref_err or slc_err))
    elseif ref_code ~= slc_code or ref_out ~= slc_out then
      failures = failures + 1
      print(string.format("FAIL %s (ref=%d, slc=%d)", path, ref_code, slc_code))
      local line, left, right = first_difference(ref_out, slc_out)
      if line then
        print(string.format("  line %d: ref=%q slc=%q", line, left, right))
      end
    else
      print("ok   " .. path)
    end
  end
end

print(string.format("\n%d/%d conformance scripts passed", total - failures, total))
if failures > 0 then
  os.exit(1)
end
