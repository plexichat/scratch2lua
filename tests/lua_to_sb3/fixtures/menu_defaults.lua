local scratch = require("scratch")

return scratch.project{
  name = "menu defaults",
  stage = {
    costumes = { "s1", "s2" },
    scripts = {
      scratch.when_green_flag(function(stage)
        stage:switch_backdrop()
      end),
    },
  },
  sprites = {
    {
      name = "Defaults",
      x = 10, y = 20, direction = 30,
      costumes = { "a", "b" },
      variables = { x = 0, y = 0, dir = 0, touching = 0, dist = 0, of_x = 0, costume = 0 },
      scripts = {
        scratch.when_green_flag(function(self)
          self:create_clone()
          self:goto_()
          self:glide_to(0.1)
          self:point_towards()
          self:switch_costume()
          self:play_sound()
          self.vars.x = self.x
          self.vars.y = self.y
          self.vars.dir = self.direction
          self.vars.touching = self:touching()
          self.vars.dist = self:distance_to()
          self.vars.of_x = self:of("x position")
          self.vars.costume = self.costume_number
        end),
      },
    },
  },
}
