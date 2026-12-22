return {
  name = "Clone",
  stage = {
    variables = { clones = 0 },
  },
  sprites = {
    {
      name = "Spawner",
      x = 0, y = 0,
      costumes = { "spawner" },
      scripts = {
        function(self)
          self:create_clone("_myself_")
          self:create_clone("_myself_")
        end,
        {
          when = "clone",
          run = function(self)
            clones = clones + 1
          end,
        },
      },
    },
  },
}
