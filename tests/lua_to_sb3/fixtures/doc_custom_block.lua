return {
  name = "Custom block",
  sprites = {
    {
      name = "Jumper",
      y = 0,
      costumes = { "jumper" },
      variables = { jumps = 0 },
      procedures = {
        jump = function(self, height)
          self:change_y(height)
          self.jumps = self.jumps + 1
        end,
      },
      scripts = {
        function(self)
          self:jump(10)
          self:jump(15)
        end,
      },
    },
  },
}
