local scratch = require("scratch")

return scratch.project{
  name = "custom blocks",
  stage = {},
  sprites = {
    {
      name = "Caller",
      x = 0, y = 0,
      variables = { fact = 0, picked = 0, jumped = 0 },
      procedures = {
        jump = {
          proccode = "jump %s",
          params = { { name = "height", type = "number", default = "" } },
          warp = false,
          body = function(self, height)
            self.y = self.y + height
            scratch.wait(0.1)
          end,
        },
        fact = {
          proccode = "fact %s",
          params = { { name = "n", type = "number", default = "" } },
          warp = true,
          body = function(self, n)
            if n < 1 then
              self.vars.fact = 1
            else
              self:fact(n - 1)
              self.vars.fact = self.vars.fact * n
            end
          end,
        },
        pick = {
          proccode = "pick %b",
          params = { { name = "flag", type = "boolean", default = "false" } },
          warp = true,
          body = function(self, flag)
            if flag then
              self.vars.picked = 1
            else
              self.vars.picked = 0
            end
          end,
        },
      },
      scripts = {
        scratch.when_green_flag(function(self)
          self:jump(5)
          self.vars.jumped = 1
          self:fact(5)
          self:pick(true)
        end),
      },
    },
  },
}
