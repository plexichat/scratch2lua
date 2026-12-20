local scratch = require("scratch")

return scratch.project{
  name = "duplicate procedures",
  stage = {},
  sprites = {
    {
      name = "Duplicator",
      variables = { first = 0, second = 0 },
      procedures = {
        first_p = {
          proccode = "do %s",
          params = { { name = "n", type = "number", default = "" } },
          warp = true,
          body = function(self, n)
            self.vars.first = n
          end,
        },
        second_p = {
          proccode = "do %s",
          params = { { name = "n", type = "number", default = "" } },
          warp = true,
          body = function(self, n)
            self.vars.second = n
          end,
        },
      },
      scripts = {
        scratch.when_green_flag(function(self)
          self:first_p(11)
          self:second_p(22)
        end),
      },
    },
  },
}
