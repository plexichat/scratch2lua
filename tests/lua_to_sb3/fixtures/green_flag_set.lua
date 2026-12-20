local scratch = require("scratch")

-- Canonical native project: green flag, local and global variables.
local START = 3

return scratch.project{
  name = "green flag set",
  stage = {
    variables = { global_counter = 0 },
    scripts = {
      scratch.when_green_flag(function(stage)
        stage.vars.global_counter = START
      end),
    },
  },
  sprites = {
    {
      name = "Sprite1",
      variables = { local_score = 0 },
      scripts = {
        scratch.when_green_flag(function(self)
          self.vars.local_score = 5
          scratch.change("global_counter", 2, "global")
        end),
      },
    },
  },
}
