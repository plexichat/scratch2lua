local scratch = require("scratch")

return scratch.project{
  name = "layer directions",
  sprites = {
    {
      name = "Layered",
      scripts = {
        scratch.when_green_flag(function(self)
          self:go_forward_backward("forward", 1)
          self:go_forward_backward("backward", 2)
          self:go_forward_backward(-1)
        end),
      },
    },
  },
}
