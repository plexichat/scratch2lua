return {
  name = "idiomatic forms",
  fps = 30,
  broadcasts = { "Go" },
  monitors = {
    { id = "qACt@1F=}YQ#rMWe^h.z", ["opcode"] = "data_variable", params = { VARIABLE = "x" }, key = "x$2", sprite_name = "Sprite1", mode = "default", x = 5, y = 5, visible = false, width = 0, height = 0, slider_min = 0, slider_max = 100, is_discrete = true },
    { id = "x7B8cv=5l+EkazVu`S{+", ["opcode"] = "data_variable", params = { VARIABLE = "out" }, key = "out", sprite_name = "Sprite1", mode = "default", x = 5, y = 40, visible = false, width = 0, height = 0, slider_min = 0, slider_max = 100, is_discrete = true },
    { id = "v$YN1TXLo5igCE?mx.-)", ["opcode"] = "data_listcontents", params = { LIST = "items" }, key = "items$2", sprite_name = "Sprite1", mode = "list", x = 5, y = 75, visible = false, width = 0, height = 0, slider_min = 0, slider_max = 100, is_discrete = true },
  },
  stage = require("stage"),
  sprites = {
    (require("sprites.Sprite1")),
  },
}
