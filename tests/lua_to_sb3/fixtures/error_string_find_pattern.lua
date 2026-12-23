return {
  name = "error string find pattern",
  stage = {},
  sprites = {
    {
      name = "Finder",
      variables = { x = 0 },
      scripts = {
        function(self)
          self.vars.x = string.find("abc", "a.c")
        end,
      },
    },
  },
}
