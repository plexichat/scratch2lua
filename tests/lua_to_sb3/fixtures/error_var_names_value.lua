local scratch = require("scratch")

return scratch.project{
  name = "error variable_names value",
  stage = {},
  sprites = {
    {
      name = "Bad",
      variables = { alias_key = 0 },
      variable_names = { alias_key = 5 },
      scripts = {
        scratch.when_green_flag(function(self)
          self.vars.alias_key = 1
        end),
      },
    },
  },
}
