local scratch = require("scratch")

return scratch.project{
  name = "recursive local table",
  stage = {},
  sprites = {
    {
      name = "Bad",
      x = 0, y = 0,
      variables = { total = 0 },
      procedures = {
        recurse = {
          proccode = "recurse %s",
          params = { { name = "n", type = "number", default = "" } },
          warp = true,
          body = function(self, n)
            local items = {}
            if n > 0 then
              self:recurse(n - 1)
            end
            self.vars.total = self.vars.total + #items
          end,
        },
      },
      scripts = {
        scratch.when_green_flag(function(self)
          self:recurse(2)
        end),
      },
    },
  },
}
