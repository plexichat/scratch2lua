local scratch = require("scratch")

return scratch.project{
  name = "nested void function",
  stage = {},
  sprites = {
    {
      name = "Caller",
      variables = { total = 0, calls = 0 },
      lists = { log = {} },
      scripts = {
        scratch.when_green_flag(function(self)
          local function bump(n)
            self.vars.total = self.vars.total + n
            self.vars.calls = self.vars.calls + 1
            table.insert(self.lists.log, n)
          end
          bump(2)
          bump(3)
          bump(5)
        end),
      },
    },
  },
}
