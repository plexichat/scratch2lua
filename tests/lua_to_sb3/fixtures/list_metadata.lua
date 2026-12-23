-- List metadata sidecars preserve original Scratch display names and order
-- while Lua keys stay safe identifiers.
return {
  name = "list metadata",
  stage = {},
  sprites = {
    {
      name = "Lister",
      variables = {},
      lists = {
        ["items$1"] = { "a", "b" },
        ["items$2"] = { "c" },
        log = {},
      },
      list_names = {
        ["items$1"] = "items",
        ["items$2"] = "items",
        log = "log",
      },
      list_order = { "items$2", "items$1", "log" },
      scripts = {
        function(self)
          local first = self.lists["items$1"]
          local second = self.lists["items$2"]
          first[#first + 1] = "x"
          second[#second + 1] = "y"
          self.lists.log[#self.lists.log + 1] = #first + #second
        end,
      },
    },
  },
}
