-- Run all stdlib extension tests with stock Lua 5.4.
--
--   lua tests/stdlib_ext/run.lua

local script = (arg and arg[0]) or "tests/stdlib_ext/run.lua"
local root = script:match("^(.*)[/\\]tests[/\\]stdlib_ext[/\\]run%.lua$")
if root == nil or root == "" then
  root = "."
end

package.path = root .. "/stdlib/?.lua;" .. root .. "/stdlib/?/init.lua;"
    .. package.path
package.path = root .. "/tests/stdlib_ext/?.lua;" .. package.path

local h = require("helpers")
h.root = root

local test_modules = {
  "test_font",
  "test_vec",
  "test_util",
  "test_obj",
  "test_mesh",
  "test_pen",
  "test_assets",
  "test_svg_hit",
  "test_audio",
  "test_perf",
}

for _, name in ipairs(test_modules) do
  local path = root .. "/tests/stdlib_ext/" .. name .. ".lua"
  local chunk, load_error = loadfile(path)
  if not chunk then
    h.group(name)
    h.ok(false, "cannot load " .. path .. ": " .. tostring(load_error))
  else
    local ok, loaded = pcall(chunk)
    if not ok then
      h.group(name)
      h.ok(false, "test file raised while loading: " .. tostring(loaded))
    elseif type(loaded) ~= "function" then
      h.group(name)
      h.ok(false, "test file did not return a function")
    else
      local ran, test_error = pcall(loaded, h)
      if not ran then
        h.group(name)
        h.ok(false, "test file raised: " .. tostring(test_error))
      end
    end
  end
end

h.finish()
