local scratch = require("scratch")

return scratch.project{
  name = "break loops",
  stage = {},
  sprites = {
    {
      name = "Breaker",
      variables = {
        for_sum = 0, last_i = 0,
        while_count = 0, last_n = 0,
        repeat_count = 0, last_r = 0,
        after = 0,
      },
      scripts = {
        scratch.when_green_flag(function(self)
          for i = 1, 10 do
            if i > 4 then
              self.vars.last_i = i
              break
            end
            self.vars.for_sum = self.vars.for_sum + i
            scratch.yield()
          end
          local n = 0
          while n < 10 do
            n = n + 1
            if n == 3 then
              self.vars.last_n = n
              break
            end
            self.vars.while_count = self.vars.while_count + 1
            scratch.yield()
          end
          local r = 0
          repeat
            r = r + 1
            if r == 2 then
              self.vars.last_r = r
              break
            end
            self.vars.repeat_count = self.vars.repeat_count + 1
            scratch.yield()
          until r >= 10
          self.vars.after = 1
        end),
      },
    },
  },
}
