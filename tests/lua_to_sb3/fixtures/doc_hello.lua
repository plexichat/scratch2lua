return {
  name = "Hello",
  sprites = {
    {
      name = "Cat",
      costumes = { "cat" },
      variables = { greeted = 0 },
      scripts = {
        function(self)
          self:say("Hello, world!")
          self.greeted = 1
        end,
      },
    },
  },
}
