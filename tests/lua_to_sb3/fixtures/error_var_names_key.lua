local scratch = require("scratch")

return scratch.project{
  name = "error variable_names key",
  stage = {},
  sprites = {
    {
      name = "Bad",
      variables = { alias_key = 0 },
      variable_names = { [1] = "score" },
      scripts = {
        scratch.when_green_flag(function(self)
          self.vars.alias_key = 1
        end),
      },
    },
  },
}
