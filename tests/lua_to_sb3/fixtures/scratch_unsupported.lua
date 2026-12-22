local scratch = require("scratch")

return scratch.project{
  name = "scratch unsupported",
  stage = {},
  sprites = {
    {
      name = "Skipper",
      variables = { before = 0, after = 0 },
      scripts = {
        scratch.when_green_flag(function(self)
          self.vars.before = 1
          scratch.unsupported("music_playDrumForBeats", 1, 0.25)
          scratch.unsupported("videoSensing_videoToggle", "on")
          self.vars.after = 1
        end),
      },
    },
  },
}
