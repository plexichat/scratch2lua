return {
  name = "idiomatic forms",
  fps = 30,
  broadcasts = { "Go" },
  monitors = {
    { id = "monitor-x", ["opcode"] = "data_variable", params = { VARIABLE = "x" }, key = "x$2", sprite_name = "Sprite1", mode = "default", x = 5, y = 5, visible = false, width = 0, height = 0, slider_min = 0, slider_max = 100, is_discrete = true },
    { id = "monitor-out", ["opcode"] = "data_variable", params = { VARIABLE = "out" }, sprite_name = "Sprite1", mode = "default", x = 5, y = 40, visible = false, width = 0, height = 0, slider_min = 0, slider_max = 100, is_discrete = true },
    { id = "monitor-items", ["opcode"] = "data_listcontents", params = { LIST = "items" }, key = "items$2", sprite_name = "Sprite1", mode = "default", x = 5, y = 75, visible = false, width = 0, height = 0, slider_min = 0, slider_max = 100, is_discrete = true },
  },
  stage = require("stage"),
  sprites = {
    (require("sprites.Sprite1")),
  },
}
