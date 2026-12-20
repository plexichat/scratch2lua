local scratch = require("scratch")

return scratch.project{
  name = "clones",
  stage = {
    variables = { clones = 0 },
  },
  sprites = {
    {
      name = "Seed",
      scripts = {
        scratch.when_green_flag(function(self)
          self:create_clone("_myself_")
          self:create_clone("_myself_")
        end),
        scratch.when_cloned(function(self)
          scratch.change("clones", 1, "global")
        end),
      },
    },
  },
}
