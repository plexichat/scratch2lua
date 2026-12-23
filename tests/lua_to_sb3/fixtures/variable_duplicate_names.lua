local scratch = require("scratch")

return scratch.project{
  name = "duplicate variable names",
  stage = {},
  sprites = {
    {
      name = "Duplicator",
      variables = { x = 0, ["x$2"] = 0, combined = 0 },
      variable_names = { ["x$2"] = "x" },
      variable_order = { "x$2", "x", "combined" },
      numeric_only = { "x$2" },
      scripts = {
        scratch.when_green_flag(function(self)
          self.n["x$2"] = 11
          self.vars.x = 22
          self.vars.combined = self.vars["x$2"] * 100 + self.vars.x
        end),
      },
    },
  },
}
