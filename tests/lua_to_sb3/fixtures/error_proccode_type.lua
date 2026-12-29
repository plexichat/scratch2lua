return {
  name = "error proccode type",
  stage = {},
  sprites = {
    {
      name = "Procs",
      procedures = {
        check = {
          proccode = "check %b",
          params = { { name = "amount", type = "number", default = "" } },
          body = function(self, amount)
            self.vars.out = amount
          end,
        },
      },
      variables = { out = 0 },
      scripts = { function(self) self:check(1) end },
    },
  },
}
