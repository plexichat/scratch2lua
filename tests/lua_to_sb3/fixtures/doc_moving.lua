return {
  name = "Moving",
  sprites = {
    {
      name = "Mover",
      x = -100, y = 0,
      costumes = { "mover" },
      variables = { steps = 0 },
      scripts = {
        function(self)
          for i = 1, 5 do
            self:move(10)
            self.steps = self.steps + 1
          end
        end,
      },
    },
  },
}
