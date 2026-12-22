local scratch = require("scratch")

return scratch.project{
  name = "list alias",
  stage = {
    lists = { Shared = { "a", "b" } },
  },
  sprites = {
    {
      name = "Aliaser",
      variables = { count = 0, joined = "", first = 0, local_count = 0 },
      lists = { local_items = { 1, 2 } },
      scripts = {
        scratch.when_green_flag(function(self)
          local shared = scratch.stage.lists.Shared
          table.insert(shared, "c")
          table.remove(shared, 1)
          self.vars.count = #shared
          self.vars.joined = scratch.list_contents(shared)
          local items = self.lists.local_items
          table.insert(items, 3)
          self.vars.local_count = #items
          self.vars.first = items[1]
        end),
      },
    },
  },
}
