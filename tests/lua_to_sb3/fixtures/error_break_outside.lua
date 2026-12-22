local scratch = require("scratch")

return scratch.project{
  name = "error break outside loop",
  stage = {},
  sprites = {
    {
      name = "Bad",
      scripts = {
        scratch.when_green_flag(function(self)
          break
        end),
      },
    },
  },
}
