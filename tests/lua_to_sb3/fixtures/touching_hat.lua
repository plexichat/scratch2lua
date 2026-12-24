local scratch = require("scratch")

return scratch.project{
  name = "touching hat",
  sprites = {
    {
      name = "Watcher",
      variables = { ran = 0 },
      scripts = {
        { when = "touching", object = "_mouse_", run = function(self)
          self.vars.ran = self.vars.ran + 1
        end },
        scratch.when_touching("_edge_", function(self)
          self.vars.ran = self.vars.ran + 1
        end),
      },
    },
  },
}
