-- Ask-label fixture: the asking sprite hides before it asks, so scratch-vm
-- puts the prompt in the ask box label instead of the sprite's bubble.
-- Otherwise the same layout as the ui_gate fixture.
return {
  name = "ui_label_gate",
  fps = 30,
  broadcasts = {},
  stage = require("stage"),
  sprites = {
    (require("sprites.Cat")),
    (require("sprites.Dog")),
  },
  monitors = {
    { id = "score", opcode = "data_variable", params = { VARIABLE = "score" },
      mode = "default", x = 5, y = 5, visible = true },
    { id = "items", opcode = "data_listcontents", params = { LIST = "items" },
      mode = "list", x = 10, y = 40, width = 110, height = 120, visible = true },
    { id = "lives", opcode = "data_variable", params = { VARIABLE = "lives" },
      sprite_name = "Cat", mode = "default", x = 10, y = 170, visible = true },
    { id = "cat_x", opcode = "motion_xposition", params = {},
      sprite_name = "Cat", mode = "default", x = 10, y = 200, visible = true },
    { id = "cat_costume", opcode = "looks_costumenumbername",
      params = { NUMBER_NAME = "number" }, sprite_name = "Cat", mode = "default",
      x = 10, y = 230, visible = true },
    { id = "timer", opcode = "sensing_timer", params = {},
      mode = "default", x = 10, y = 260, visible = true },
    { id = "big", opcode = "data_variable", params = { VARIABLE = "big" },
      mode = "large", x = 10, y = 290, visible = true },
    { id = "secret", opcode = "data_variable", params = { VARIABLE = "secret" },
      mode = "default", x = 150, y = 10, visible = false },
    { id = "log", opcode = "data_listcontents", params = { LIST = "log" },
      mode = "list", x = 300, y = 10, width = 110, height = 120, visible = false },
  },
}
