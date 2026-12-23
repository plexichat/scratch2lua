local scratch = require("scratch")

return scratch.project{
  name = "error variable_order entry",
  stage = {},
  sprites = {
    {
      name = "Bad",
      variables = { x = 0 },
      variable_order = { 1 },
      scripts = {
        scratch.when_green_flag(function(self)
          self.vars.x = 1
        end),
      },
    },
  },
}
