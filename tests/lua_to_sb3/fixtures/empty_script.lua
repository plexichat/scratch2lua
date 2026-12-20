local scratch = require("scratch")

return scratch.project{
  name = "empty scripts",
  stage = {
    scripts = {
      scratch.when_green_flag(function(stage)
      end),
      scratch.when_broadcast("nothing", function(stage)
      end),
    },
  },
  sprites = {
    {
      name = "Idle",
      variables = { ready = 0 },
      scripts = {
        scratch.when_green_flag(function(self)
          self.vars.ready = 1
        end),
      },
    },
  },
}
