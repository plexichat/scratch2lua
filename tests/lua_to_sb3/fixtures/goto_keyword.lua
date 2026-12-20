local scratch = require("scratch")

return scratch.project{
  name = "keyword method",
  stage = {},
  sprites = {
    {
      name = "Target",
      x = 30, y = 40,
      scripts = {},
    },
    {
      name = "Pointer",
      x = 100, y = 50,
      scripts = {
        scratch.when_green_flag(function(self)
          self:goto("Target")
        end),
      },
    },
  },
}
