return {
  name = "List",
  sprites = {
    {
      name = "Collector",
      costumes = { "collector" },
      variables = { total = 0, count = 0 },
      lists = { items = {} },
      scripts = {
        function(self)
          table.insert(self.items, 4)
          table.insert(self.items, 7)
          table.insert(self.items, 9)
          self.count = #self.items
          for i, v in ipairs(self.items) do
            self.total = self.total + v
          end
        end,
      },
    },
  },
}
