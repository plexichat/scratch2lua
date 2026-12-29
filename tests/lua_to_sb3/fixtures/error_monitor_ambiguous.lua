return {
  name = "error monitor ambiguous",
  stage = {},
  sprites = {
    {
      name = "Dup",
      variables = { x = 0, ["x$2"] = 0 },
      variable_names = { ["x$2"] = "x" },
      scripts = { function(self) end },
    },
  },
  monitors = {
    { id = "m", opcode = "data_variable", params = { VARIABLE = "x" }, sprite_name = "Dup", visible = true },
  },
}
