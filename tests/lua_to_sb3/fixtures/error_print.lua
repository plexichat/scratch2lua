local scratch = require("scratch")

return scratch.project{
  name = "error print",
  stage = {},
  sprites = {
    {
      name = "Bad",
      scripts = {
        scratch.when_green_flag(function(self)
          print("hello")
        end),
      },
    },
  },
}
