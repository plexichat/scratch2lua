local scratch = require("scratch")

return scratch.project{
  name = "early return",
  stage = {},
  sprites = {
    {
      name = "Returner",
      variables = { before = 0, after = 0 },
      scripts = {
        scratch.when_green_flag(function(self)
          self.vars.before = 1
          if self.vars.before == 1 then
            return
          end
          self.vars.after = 2
        end),
        scratch.when_key_pressed("space", function(self)
          if false then
            return
          end
          self.vars.after = 3
        end),
      },
    },
  },
}
