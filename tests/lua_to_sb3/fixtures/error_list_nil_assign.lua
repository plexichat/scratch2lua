-- Assigning nil to a single list item has no Scratch representation; only the
-- reverse delete-all loop is accepted.
return {
  name = "error list nil assign",
  stage = {},
  sprites = {
    {
      name = "Bad",
      variables = {},
      lists = { items = { "a", "b" } },
      scripts = {
        function(self)
          self.lists.items[1] = nil
        end,
      },
    },
  },
}
