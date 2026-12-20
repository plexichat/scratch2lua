local scratch = require("scratch")

return scratch.project{
  name = "stage globals",
  stage = {
    variables = { score = 0 },
    scripts = {
      scratch.when_green_flag(function(stage)
        stage.vars.score = 7
      end),
    },
  },
  sprites = {
    {
      name = "Shadow",
      variables = { score = 0, global_seen = 0 },
      scripts = {
        scratch.when_green_flag(function(self)
          self.vars.score = 3
          scratch.set("score", 9, "global")
          self.vars.global_seen = scratch.stage.vars.score
        end),
      },
    },
  },
}
