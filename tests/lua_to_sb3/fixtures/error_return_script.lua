return {
  name = "error return script",
  stage = {},
  sprites = {
    {
      name = "ScriptReturn",
      variables = { x = 0 },
      scripts = {
        function(self)
          return 1
        end,
      },
    },
  },
}
