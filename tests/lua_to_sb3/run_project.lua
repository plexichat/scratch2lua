-- Run a native-Lua Scratch project directly under the Lua stdlib runtime.
--
--   lua tests/lua_to_sb3/run_project.lua PROJECT.lua
--
-- Environment:
--   S2L_FRAMES  number of frames to run (default: until all threads finish)
--   S2L_SEED    deterministic PRNG seed
--   S2L_TRACE   "1" prints one JSON trace line per frame
--   S2L_INPUTS  optional Lua file returning frame -> input table

local script = arg[0] or "tests/lua_to_sb3/run_project.lua"
local dir = script:match("^(.*)[/\\][^/\\]*$") or "."
local root = dir .. "/../.."
package.path = root .. "/stdlib/?.lua;" .. root .. "/stdlib/?/init.lua;" .. package.path

local scratch = require("scratch")
local project_path = arg[1] or os.getenv("S2L_PROJECT")
if not project_path then
  io.stderr:write("usage: lua run_project.lua PROJECT.lua\n")
  os.exit(2)
end

local project = dofile(project_path)
local frames = tonumber(os.getenv("S2L_FRAMES") or "")
local seed = tonumber(os.getenv("S2L_SEED") or "")
local trace = os.getenv("S2L_TRACE") == "1"
local opts = { frames = frames, seed = seed, trace = trace }

local inputs_path = os.getenv("S2L_INPUTS")
if inputs_path and inputs_path ~= "" then
  local input_table = dofile(inputs_path)
  if type(input_table) == "table" then
    if type(input_table.frames) == "table" then
      local frames = input_table.frames
      opts.inputs = function(frame) return frames[frame] or {} end
      if type(input_table.answers) == "table" then
        opts.answers = input_table.answers
      end
    else
      opts.inputs = function(frame) return input_table[frame] or {} end
    end
  end
end

scratch.run(project, opts)
