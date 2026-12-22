local scratch = require("scratch")

return scratch.project{
  name = "scratch not",
  stage = {},
  sprites = {
    {
      name = "Negator",
      variables = { a = 0, b = 0, c = 0, flag = 0 },
      scripts = {
        scratch.when_green_flag(function(self)
          if scratch.not_(false) then
            self.vars.a = 1
          end
          if scratch.not_(true) then
            self.vars.b = 1
          else
            self.vars.b = 2
          end
          if scratch.not_(self.vars.flag) then
            self.vars.c = 1
          end
          self.vars.flag = 1
          if scratch.not_(self.vars.flag) then
            self.vars.c = self.vars.c + 10
          end
        end),
      },
    },
  },
}
