return {
  name = "monitor metadata",
  stage = {
    variables = { score = 0 },
    lists = {},
  },
  sprites = {
    {
      name = "Runner",
      variables = { out = 0, x = 0, ["x$2"] = 0 },
      variable_names = { ["x$2"] = "x" },
      lists = { items = {}, ["items$2"] = {} },
      list_names = { ["items$2"] = "items" },
      scripts = {
        function(self)
          self.vars.out = self.vars.out + 1
        end,
      },
    },
  },
  monitors = {
    {
      id = "arbitrary-1",
      opcode = "data_variable",
      params = { VARIABLE = "score" },
      value = 42,
      mode = "slider",
      slider_min = 1,
      slider_max = 100,
      is_discrete = false,
      visible = true,
    },
    {
      id = "arbitrary-2",
      opcode = "data_variable",
      params = { VARIABLE = "x" },
      key = "x$2",
      sprite_name = "Runner",
      value = "hi",
      visible = true,
    },
    {
      id = "arbitrary-3",
      opcode = "data_listcontents",
      params = { LIST = "items" },
      key = "items$2",
      sprite_name = "Runner",
      value = { "a", "b" },
      mode = "list",
      visible = true,
    },
    {
      id = "stale-1",
      opcode = "data_variable",
      params = { VARIABLE = "gone" },
      sprite_name = "Runner",
      value = "no",
      visible = false,
    },
    {
      id = "var_3",
      opcode = "data_variable",
      params = { VARIABLE = "x" },
      sprite_name = "Runner",
      visible = false,
    },
    {
      id = "motion_xposition",
      opcode = "motion_xposition",
      params = {},
      mode = "default",
      visible = false,
    },
  },
}
