local scratch = require("scratch")

return scratch.project{
  name = "recursive locals",
  stage = {},
  sprites = {
    {
      name = "Counter",
      x = 0, y = 0,
      variables = { total = 0, depth = 0, order = 0, ping_sum = 0, pong_sum = 0 },
      procedures = {
        sum_to = {
          proccode = "sum to %s",
          params = { { name = "n", type = "number", default = "" } },
          warp = true,
          body = function(self, n)
            local current = n
            local acc = 0
            if current > 0 then
              self:sum_to(current - 1)
              acc = current
            end
            self.vars.total = self.vars.total + acc
          end,
        },
        walk = {
          proccode = "walk %s",
          params = { { name = "n", type = "number", default = "" } },
          warp = false,
          body = function(self, n)
            local current = n
            local label = current * 10
            if current > 0 then
              self:walk(current - 1)
              self.vars.order = self.vars.order * 10 + current
            end
            self.vars.depth = self.vars.depth + label
          end,
        },
        ping = {
          proccode = "ping %s",
          params = { { name = "n", type = "number", default = "" } },
          warp = true,
          body = function(self, n)
            local value = n
            if value > 0 then
              self:pong(value - 1)
            end
            self.vars.ping_sum = self.vars.ping_sum + value
          end,
        },
        pong = {
          proccode = "pong %s",
          params = { { name = "n", type = "number", default = "" } },
          warp = true,
          body = function(self, n)
            local value = n
            if value > 0 then
              self:ping(value - 1)
            end
            self.vars.pong_sum = self.vars.pong_sum + value
          end,
        },
      },
      scripts = {
        scratch.when_green_flag(function(self)
          self:sum_to(4)
          self:walk(3)
          self:ping(3)
        end),
      },
    },
  },
}
