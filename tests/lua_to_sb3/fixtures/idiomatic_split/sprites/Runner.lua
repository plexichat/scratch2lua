local runtime = require("scratch")
local vars_1 = require("sprites.Runner.vars")
local lists_1 = require("sprites.Runner.lists")
local scripts_1 = require("sprites.Runner.green_flag")
local scripts_2 = require("sprites.Runner.clicked")
local procedures_1 = require("sprites.Runner.proc")
local bump = procedures_1.bump

return {
  name = "Runner",
  x = 0, y = 0, direction = 90, size = 100,
  visible = true,
  rotation_style = "all around",
  layer_order = 1,
  costumes = { "costume1" },
  sounds = {},
  variables = { local_count = vars_1.local_count, answer = vars_1.answer },
  lists = { items = lists_1.items },
  procedures = { bump = bump },
  scripts = { scripts_1[1], scripts_2[1] },
}
