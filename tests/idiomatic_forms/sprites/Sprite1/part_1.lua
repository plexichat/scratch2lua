local runtime = require("scratch")

return {
  value = 1,
  run = function(self)
    self.vars.out = self.vars.out + 1
  end,
}
