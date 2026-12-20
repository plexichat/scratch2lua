local scratch = require("scratch")

return scratch.project{
  name = "sanitized parameter",
  stage = {},
  sprites = {
    {
      name = "Sanitize",
      variables = { out = 0 },
      procedures = {
        Replace = {
          proccode = "Replace %s",
          params = { { name = "stop?", type = "number", default = "" } },
          warp = true,
          body = function(self, stop)
            self.vars.out = stop * 2
          end,
        },
      },
      scripts = {
        scratch.when_green_flag(function(self)
          self:Replace(21)
        end),
      },
    },
  },
}
