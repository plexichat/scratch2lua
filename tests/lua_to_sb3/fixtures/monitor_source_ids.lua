return {
  name = "monitor source ids",
  stage = {
    variables = { score = 0 },
  },
  sprites = {
    {
      name = "Ghost",
      variables = {},
      scripts = { function(self) end },
    },
    {
      name = "A",
      variables = { x = 0 },
      scripts = { function(self) end },
    },
    {
      name = "B",
      variables = { x = 0 },
      lists = { items = {} },
      variable_ids = { x = "orig-var-b" },
      list_ids = { items = "orig-list-b" },
      scripts = { function(self) end },
    },
  },
  monitors = {
    {
      id = "orig-var-b",
      opcode = "data_variable",
      params = { VARIABLE = "x" },
      key = "x",
      sprite_name = "Ghost",
      value = 7,
      visible = true,
    },
    {
      id = "orig-list-b",
      opcode = "data_listcontents",
      params = { LIST = "items" },
      key = "items",
      sprite_name = "Ghost",
      value = { "a", "b" },
      mode = "list",
      visible = true,
    },
  },
}
