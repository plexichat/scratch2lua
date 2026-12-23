local scratch = require("scratch")

return scratch.project{
  name = "error variable_names unknown",
  stage = {},
  sprites = {
    {
      name = "Bad",
      variables = { alias_key = 0 },
      variable_names = { ghost = "missing" },
      scripts = {
        scratch.when_green_flag(function(self)
          self.vars.alias_key = 1
        end),
      },
    },
  },
}
