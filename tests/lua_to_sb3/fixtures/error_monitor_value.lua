return {
  name = "error monitor value",
  stage = {
    lists = { items = {} },
  },
  monitors = {
    { id = "m", opcode = "data_listcontents", params = { LIST = "items" }, value = "not a list", visible = true },
  },
}
