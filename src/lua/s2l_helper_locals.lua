-- Bind helper function references used repeatedly inside one emitted function
-- to function locals, so each call is a register read instead of GETUPVAL.
-- The module-level helper aliases inserted by helper_defs.decorate stay the
-- outer bindings; these locals cache them at function entry.

local helper_defs = require("s2l_helper_defs")
local HELPER_BY_LEN = helper_defs.helper_by_len

local M = {}

local THRESHOLD = 2

-- `body` is the function body lines without the header and closing `end`;
-- `indent` is the body indentation string; `params` optionally names the
-- function's parameters so a parameter that shadows a helper is never cached
-- against itself.
function M.insert(body, indent, params)
  if #body == 0 then return body end
  local text = table.concat(body, "\n")
  if not string.find(text, "(", 1, true) then return body end
  local counts = helper_defs.scan_bare_call_counts(text, HELPER_BY_LEN)
  local names = {}
  for name, count in pairs(counts) do
    if count >= THRESHOLD and not (params and params[name]) then
      names[#names + 1] = name
    end
  end
  if #names == 0 then return body end
  table.sort(names)
  local out = {}
  for _, name in ipairs(names) do
    out[#out + 1] = indent .. "local " .. name .. " = " .. name
  end
  for _, line in ipairs(body) do out[#out + 1] = line end
  return out
end

return M
