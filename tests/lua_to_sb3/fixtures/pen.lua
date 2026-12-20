local scratch = require("scratch")

return scratch.project{
  name = "pen",
  stage = {},
  sprites = {
    {
      name = "Artist",
      x = 0, y = 0,
      variables = { done = 0 },
      scripts = {
        scratch.when_green_flag(function(self)
          self:pen_clear()
          self:set_pen_color(0xFF0000)
          self:set_pen_size(3)
          self:pen_down()
          self:move(10)
          self:pen_up()
          self:stamp()
          self.vars.done = 1
        end),
      },
    },
  },
}
