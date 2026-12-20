local scratch = require("scratch")

return scratch.project{
  name = "list ops",
  stage = {},
  sprites = {
    {
      name = "Lister",
      variables = { total = 0, first = 0, last = 0, combined = 0 },
      lists = { items = {} },
      scripts = {
        scratch.when_green_flag(function(self)
          table.insert(self.lists.items, 5)
          table.insert(self.lists.items, 10)
          table.insert(self.lists.items, 2, 7)
          self.vars.total = #self.lists.items
          self.vars.first = self.lists.items[1]
          self.lists.items[2] = 99
          table.remove(self.lists.items, 1)
          self.vars.last = self.lists.items[#self.lists.items]
          local t = { 1, 2, 3 }
          self.vars.total = self.vars.total + #t
          local m = { x = 11, y = 22 }
          self.vars.combined = m.x + m.y
        end),
      },
    },
  },
}
