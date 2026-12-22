local scratch = require("scratch")

return scratch.project{
  name = "math random",
  stage = {},
  sprites = {
    {
      name = "Roller",
      variables = { a = 0, b = 0, c = 0 },
      scripts = {
        scratch.when_green_flag(function(self)
          self.vars.a = math.random(1, 6)
          self.vars.b = math.random(1, 6)
          self.vars.c = math.random(10, 20)
        end),
      },
    },
  },
}
