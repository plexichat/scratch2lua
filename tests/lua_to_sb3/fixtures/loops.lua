local scratch = require("scratch")

return scratch.project{
  name = "loops",
  stage = {},
  sprites = {
    {
      name = "Looper",
      variables = { count = 0, ticks = 0, finished = 0, spin = 0 },
      scripts = {
        scratch.when_green_flag(function(self)
          for _ = 1, 5 do
            self.vars.count = self.vars.count + 1
            scratch.yield()
          end
          for i = 1, 4 do
            self.vars.count = self.vars.count + i
            scratch.yield()
          end
          while self.vars.count < 18 do
            self.vars.count = self.vars.count + 1
            scratch.yield()
          end
          repeat
            self.vars.count = self.vars.count + 1
            scratch.yield()
          until self.vars.count >= 20
          while self.vars.ticks < 3 do
            self.vars.ticks = self.vars.ticks + 1
            scratch.yield()
          end
          self.vars.finished = 1
          while true do
            self.vars.spin = self.vars.spin + 1
            scratch.yield()
          end
        end),
      },
    },
  },
}
