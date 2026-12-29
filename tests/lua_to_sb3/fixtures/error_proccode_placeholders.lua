return {
  name = "error proccode placeholders",
  stage = {},
  sprites = {
    {
      name = "Procs",
      procedures = {
        jump = {
          proccode = "jump",
          params = { { name = "height", type = "number", default = "" } },
          body = function(self, height)
            self.vars.out = height
          end,
        },
      },
      variables = { out = 0 },
      scripts = { function(self) self:jump(1) end },
    },
  },
}
