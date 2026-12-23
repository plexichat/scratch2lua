return {
  name = "error return loop condition",
  stage = {},
  sprites = {
    {
      name = "LoopCond",
      variables = { x = 0 },
      procedures = {
        get = {
          proccode = "get",
          params = {},
          warp = true,
          body = function(self)
            return 1
          end,
        },
      },
      scripts = {
        function(self)
          while self:get() == 1 do
            self.vars.x = 1
          end
        end,
      },
    },
  },
}
