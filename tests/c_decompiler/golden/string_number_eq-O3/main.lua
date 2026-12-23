local base = (arg and arg[0] or "main.lua"):match("^(.*[/\\])") or ""
package.path = base .. "stdlib/?.lua;" .. base .. "?.lua;" .. package.path
local runtime = require("scratch")
local project = require("project")
local run = runtime.run

local frames = tonumber(os.getenv("S2L_FRAMES") or "")
local seed = tonumber(os.getenv("S2L_SEED") or "")
local trace = os.getenv("S2L_TRACE") == "1"

local ok, input_table = pcall(dofile, base .. "inputs.lua")
local opts = { frames = frames, seed = seed, trace = trace }
if ok and type(input_table) == "table" then
  opts.inputs = function(frame) return input_table[frame] or {} end
end
run(project, opts)
