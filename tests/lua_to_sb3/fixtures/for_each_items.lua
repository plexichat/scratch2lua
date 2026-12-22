local scratch = require("scratch")

return scratch.project{
  name = "for_each_items",
  stage = {},
  sprites = {
    {
      name = "Iterator",
      variables = { sum = 0, seen = 0, last = 0, extra = 0 },
      lists = { items = { 2, 4, 6 } },
      scripts = {
        scratch.when_green_flag(function(self)
          scratch.for_each("item", "items", function()
            self.vars.seen = self.vars.seen + 1
            self.vars.sum = self.vars.sum + self.vars.item
            self.vars.last = self.vars.item
          end)
          scratch.for_each("item", "items", function()
            self.vars.extra = self.vars.extra + 1
            if self.vars.extra == 1 then
              table.insert(self.lists.items, 8)
            end
          end)
        end),
      },
    },
  },
}
