local scratch = require("scratch")

return scratch.project{
  name = "method aliases",
  stage = { costumes = { "backdrop1", "backdrop2" } },
  sprites = {
    {
      name = "Mover",
      costumes = { "costume1", "costume2" },
      variables = { hits = 0 },
      scripts = {
        function(self)
          self:point_in_direction(45)
          self:switch_costume_to("costume2")
          self:switch_backdrop_to("backdrop2")
          self:switch_backdrop_to_and_wait("backdrop1")
        end,
        scratch.when_touching(self, function(self)
          self.vars.hits = self.vars.hits + 1
        end),
      },
    },
  },
}
