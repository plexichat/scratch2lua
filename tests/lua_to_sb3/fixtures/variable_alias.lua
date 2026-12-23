local scratch = require("scratch")

return scratch.project{
  name = "variable aliases",
  stage = {
    variables = { global_alias = 0 },
    variable_names = { global_alias = "Global score!" },
  },
  sprites = {
    {
      name = "Aliaser",
      variables = { alias_key = 0 },
      variable_names = { alias_key = "My score: player's total!" },
      scripts = {
        scratch.when_green_flag(function(self)
          self.vars.alias_key = 42
          stage.vars.global_alias = 7
        end),
      },
    },
  },
}
