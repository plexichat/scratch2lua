local scratch = require("scratch")

return scratch.project{
  name = "if else",
  stage = {},
  sprites = {
    {
      name = "Decider",
      x = 0, y = 0,
      variables = { branch = "", kind = "" },
      scripts = {
        scratch.when_green_flag(function(self)
          self.vars.branch = "none"
          if self.x > 0 then
            self.vars.branch = "pos"
          elseif self.x < 0 then
            self.vars.branch = "neg"
          else
            self.vars.branch = "zero"
          end
          if self.vars.branch == "zero" then
            self.vars.kind = "A"
          else
            self.vars.kind = "B"
          end
          scratch.if_else(scratch.bool(1), function()
            scratch.set("kind", "A!")
          end, function()
            scratch.set("kind", "bad")
          end)
        end),
      },
    },
  },
}
