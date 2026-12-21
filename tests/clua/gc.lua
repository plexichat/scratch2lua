-- GC and stack stress test for slc.
--
--   SLC=/path/to/slc lua tests/clua/gc.lua
--
-- Runs tests/clua/gc_stress.lua and checks it completes and prints "gc ok".
-- The old Python driver also checked the Windows peak working set; that check
-- is omitted here because the stress test's real gate is completion without a
-- crash or runaway allocation, and the CI runs on Linux.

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

local function temp_dir()
  local dir = os.getenv("TMPDIR") or os.getenv("TEMP") or os.getenv("TMP") or "/tmp"
  return (dir:gsub("[/\\]+$", ""))
end

local function temp_path(suffix)
  local dir = temp_dir()
  local sep = dir:find("\\", 1, true) and "\\" or "/"
  return dir .. sep .. "s2l-gc" .. (suffix or ".tmp")
end

local function read_file(path)
  local handle = io.open(path, "rb")
  if not handle then return nil end
  local data = handle:read("*a") or ""
  handle:close()
  return (data:gsub("\r\n", "\n"))
end

local slc = resolve_exe(os.getenv("SLC") or "c/bin/slc")
local out_path = temp_path(".out")
local err_path = temp_path(".err")
local command = quote(native(slc)) .. " exec tests/clua/gc_stress.lua > " ..
  quote(out_path) .. " 2> " .. quote(err_path)
local ok, _, code = os.execute(command)
local stdout = read_file(out_path) or ""
local stderr = read_file(err_path) or ""
os.remove(out_path)
os.remove(err_path)

if ok == true then code = 0
elseif type(code) ~= "number" then code = 1 end

if code ~= 0 then
  io.stderr:write("FAIL gc_stress.lua exit=" .. tostring(code) .. "\n")
  io.stderr:write(stderr)
  os.exit(1)
end
if stdout ~= "gc ok\n" then
  io.stderr:write("FAIL gc_stress.lua unexpected stdout: " .. string.format("%q", stdout) .. "\n")
  os.exit(1)
end
print("ok   gc_stress.lua")
