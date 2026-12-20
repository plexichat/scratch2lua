local scratch = require("scratch")

return scratch.project{
  name = "unicode names",
  stage = {
    variables = { ["global score"] = 0 },
  },
  sprites = {
    {
      name = "猫 Cat",
      variables = { ["my score"] = 0 },
      lists = { ["my list"] = { "a", "b" } },
      scripts = {
        scratch.when_green_flag(function(self)
          self.vars["my score"] = 42
          self.lists["my list"][2] = "z"
          stage.vars["global score"] = 7
        end),
      },
    },
  },
}
