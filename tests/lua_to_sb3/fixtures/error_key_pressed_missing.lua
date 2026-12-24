local scratch = require("scratch")

return scratch.project{
  sprites = {
    {
      name = "Keyless",
      scripts = {
        scratch.when_green_flag(function(self)
          self.vars.down = self:key_pressed() and 1 or 0
        end),
      },
    },
  },
}
