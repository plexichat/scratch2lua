local scratch = require("scratch")

return scratch.project{
  name = "error table depth 3",
  stage = {},
  sprites = {
    {
      name = "Bad",
      variables = { x = 0 },
      scripts = {
        scratch.when_green_flag(function(self)
          local deep = {
            a = {
              b = {
                c = 1,
              },
            },
          }
          self.vars.x = deep.a.b.c
        end),
      },
    },
  },
}
