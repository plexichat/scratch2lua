return {
  name = "error string lower value",
  stage = {},
  sprites = {
    {
      name = "Lowerer",
      variables = { x = "" },
      scripts = {
        function(self)
          self.vars.x = string.lower("HELLO")
        end,
      },
    },
  },
}
