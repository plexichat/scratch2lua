return {
  name = "error map mixed",
  stage = {},
  sprites = {
    {
      name = "MixedMap",
      variables = { x = 0 },
      scripts = {
        function(self)
          local t = {}
          t[#t + 1] = "a"
          t["x"] = 1
          self.vars.x = t["x"]
        end,
      },
    },
  },
}
