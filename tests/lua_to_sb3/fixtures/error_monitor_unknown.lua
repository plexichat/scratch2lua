return {
  name = "error monitor unknown",
  stage = { variables = { score = 0 } },
  monitors = {
    { id = "m", opcode = "data_variable", params = { VARIABLE = "missing" }, key = "missing", visible = true },
  },
}
