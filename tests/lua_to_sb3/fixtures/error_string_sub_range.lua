return {
  name = "error string sub range",
  stage = {},
  sprites = {
    {
      name = "Subber",
      variables = { x = "" },
      scripts = {
        function(self)
          self.vars.x = string.sub("hello", 1, 2, 3)
        end,
      },
    },
  },
}
