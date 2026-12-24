local scratch = require("scratch")

return scratch.project{
  name = "menu targets",
  sprites = {
    {
      name = "Targets",
      x = 42, y = 0,
      variables = { of_self = 0, of_stage = 0, dist_self = 0 },
      scripts = {
        scratch.when_green_flag(function(self)
          self.vars.of_self = self:of("x position", self)
          self.vars.of_stage = self:of("backdrop #", stage)
          self.vars.dist_self = self:distance_to(self)
        end),
      },
    },
  },
}
