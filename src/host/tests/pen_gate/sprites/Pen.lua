-- Pen: frame 0 draws a line; frame 1 records the host reset merge tail,
-- then stamps and draws a second line.
local scratch = require("scratch")

local function when_green_flag(self)
  self:pen_down()
  self:move(10)
  self:pen_up()
  scratch.wait(0)
  local runtime = self.__state.__runtime
  self.vars.tail_n = runtime.pen_tail_n
  self.vars.tail_target = runtime.pen_tail_target and 1 or 0
  self:stamp()
  self:pen_down()
  self:move(5)
  self:pen_up()
end

return {
  name = "Pen",
  x = 0, y = 0, direction = 90, size = 100,
  visible = true, draggable = false,
  rotation_style = "all around",
  layer_order = 1,
  current_costume = 0,
  volume = 100,
  costumes = {},
  sounds = {},
  variables = { tail_n = 0, tail_target = 0 },
  lists = {},
  procedures = {},
  scripts = {
    scratch.when_green_flag(when_green_flag),
  },
}
