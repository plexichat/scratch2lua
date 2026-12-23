return {
  name = "error return multi",
  stage = {},
  sprites = {
    {
      name = "Multi",
      variables = { x = 0 },
      procedures = {
        pair = {
          proccode = "pair",
          params = {},
          warp = true,
          body = function(self)
            return 1, 2
          end,
        },
      },
      scripts = {
        function(self)
          self:pair()
        end,
      },
    },
  },
}
