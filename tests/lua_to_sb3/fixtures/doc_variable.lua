return {
  name = "Variable",
  stage = {
    variables = { score = 0 },
  },
  sprites = {
    {
      name = "Counter",
      costumes = { "counter" },
      variables = { best = 0 },
      scripts = {
        function(self)
          for i = 1, 3 do
            score = score + 1
            if score > self.best then
              self.best = score
            end
          end
        end,
      },
    },
  },
}
