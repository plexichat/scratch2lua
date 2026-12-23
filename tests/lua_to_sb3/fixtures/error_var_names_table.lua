local scratch = require("scratch")

return scratch.project{
  name = "error variable_names table",
  stage = {},
  sprites = {
    {
      name = "Bad",
      variables = { alias_key = 0 },
      variable_names = "alias_key",
      scripts = {
        scratch.when_green_flag(function(self)
          self.vars.alias_key = 1
        end),
      },
    },
  },
}
