local scratch = require("scratch")

return scratch.project{
  name = "stage properties",
  stage = {
    scripts = {
      scratch.when_green_flag(function(stage)
        stage.x = 10
        stage.y = 20
        stage.direction = 45
        stage.size = 50
        stage.visible = false
        stage:stop_other_scripts()
      end),
    },
  },
  sprites = {
    {
      name = "Stopper",
      scripts = {
        scratch.when_green_flag(function(self)
          self:stop_other_scripts()
        end),
      },
    },
  },
}
