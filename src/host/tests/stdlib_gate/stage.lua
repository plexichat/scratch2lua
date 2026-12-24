-- Loads every module in the runtime stdlib as the fixture project's stage, so
-- opening the engine parses and runs the whole stdlib tree with whichever
-- backend the build selected. LuaJIT only accepts Lua 5.1/5.2 syntax, so a
-- stray `//`, `&`, `|`, `<<`, `>>` or `~` in stdlib/ fails here instead of in
-- the first packaged exe.
local scratch = require("scratch")

local modules = {
  "scratch",
  "scratch.assets",
  "scratch.audio",
  "scratch.bytes",
  "scratch.font",
  "scratch.inflate",
  "scratch.mesh",
  "scratch.obj",
  "scratch.pen",
  "scratch.png",
  "scratch.runtime.assets",
  "scratch.runtime.clones",
  "scratch.runtime.control",
  "scratch.runtime.data",
  "scratch.runtime.events",
  "scratch.runtime.inputs",
  "scratch.runtime.looks",
  "scratch.runtime.monitors",
  "scratch.runtime.motion",
  "scratch.runtime.oo",
  "scratch.runtime.operators",
  "scratch.runtime.pen",
  "scratch.runtime.pen_helpers",
  "scratch.runtime.project",
  "scratch.runtime.runtime",
  "scratch.runtime.scheduler",
  "scratch.runtime.sensing",
  "scratch.runtime.sound",
  "scratch.runtime.state",
  "scratch.runtime.target",
  "scratch.runtime.target_methods",
  "scratch.runtime.target_object",
  "scratch.runtime.threads",
  "scratch.runtime.trace",
  "scratch.runtime.trace_support",
  "scratch.runtime.values",
  "scratch.runtime.vec",
  "scratch.svg",
  "scratch.svg_hit",
  "scratch.util",
  "scratch.vec",
  "scratch.wav",
}

for i = 1, #modules do
  require(modules[i])
end

return {
  name = "Stage",
  current_costume = 0,
  volume = 100,
  scripts = {},
}
