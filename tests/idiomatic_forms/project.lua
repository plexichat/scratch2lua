return {
  name = "idiomatic forms",
  fps = 30,
  broadcasts = { "Go" },
  monitors = {
    { id = "monitor-score", ["opcode"] = "data_variable", params = { VARIABLE = "score" }, key = "score", sprite_name = "Sprite1", mode = "default", x = 5, y = 5, visible = false, width = 0, height = 0, slider_min = 0, slider_max = 100, is_discrete = true },
  },
  stage = require("stage"),
  sprites = {
    (require("sprites.Sprite1")),
  },
}
