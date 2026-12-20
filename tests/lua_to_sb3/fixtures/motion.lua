local scratch = require("scratch")

return scratch.project{
  name = "motion",
  stage = {},
  sprites = {
    {
      name = "Mover",
      x = 0, y = 0,
      scripts = {
        scratch.when_green_flag(function(self)
          self:goto_xy(10, 20)
          self:move(10)
          self:turn_right(90)
          self:change_y(-5)
          self:set_size(150)
          self.direction = 45
          self:say("moved")
        end),
      },
    },
  },
}
