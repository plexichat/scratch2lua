local scratch = require("scratch")

return scratch.project{
  name = "param assign",
  stage = {},
  sprites = {
    {
      name = "Mutator",
      x = 0, y = 0,
      variables = { total = 0, flag = 0 },
      procedures = {
        accumulate = {
          proccode = "accumulate %s %b",
          params = {
            { name = "amount", type = "number", default = "0" },
            { name = "flag", type = "boolean", default = "false" },
          },
          warp = true,
          body = function(self, amount, flag)
            amount = amount + 1
            flag = not flag
            self.vars.total = self.vars.total + amount
            if flag then
              self.vars.flag = 1
            end
          end,
        },
      },
      scripts = {
        scratch.when_green_flag(function(self)
          self:accumulate(4, false)
          self:accumulate(9, true)
        end),
      },
    },
  },
}
