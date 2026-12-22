local scratch = require("scratch")

return scratch.project{
  name = "local shadowing",
  stage = {},
  sprites = {
    {
      name = "Shadower",
      variables = { sum = 0, outer = 0, inner = 0 },
      scripts = {
        scratch.when_green_flag(function(self)
          local x = 1
          local sum = 0
          do
            local x = 2
            sum = sum + x
            self.vars.inner = x
          end
          sum = sum + x
          self.vars.outer = x
          self.vars.sum = sum
        end),
      },
    },
  },
}
