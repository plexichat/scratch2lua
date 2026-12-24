local scratch = require("scratch")

return scratch.project{
  name = "show hide",
  stage = {
    variables = { score = 0 },
    lists = { log = {} },
    scripts = {
      scratch.when_green_flag(function(stage)
        stage:show_variable("score")
        stage:hide_variable("score")
        stage:show_list("log")
        stage:hide_list("log")
        scratch.show_variable("score", "global")
        scratch.hide_variable("score", "global")
        scratch.show_list("log", "global")
        scratch.hide_list("log", "global")
        scratch.show_variable(stage, "score")
        scratch.hide_variable(stage, "score")
        scratch.show_list(stage, "log")
        scratch.hide_list(stage, "log")
      end),
    },
  },
  sprites = {
    {
      name = "Viewer",
      variables = { local_score = 0 },
      lists = { items = {} },
      scripts = {
        scratch.when_green_flag(function(self)
          self:show_variable("local_score")
          self:hide_variable("local_score")
          self:show_list("items")
          self:hide_list("items")
          scratch.show_variable(self, "local_score")
          scratch.hide_variable(self, "local_score")
          scratch.show_list(self, "items")
          scratch.hide_list(self, "items")
          self.vars.local_score = 1
        end),
      },
    },
    {
      name = "Shadower",
      variables = { score = 2 },
      scripts = {
        scratch.when_green_flag(function(self)
          self:show_variable("score")
          scratch.show_variable("score", "global")
          self:hide_variable("score")
          scratch.hide_variable("score", "global")
        end),
      },
    },
    {
      name = "Duplicator",
      variables = { x = 0, ["x$2"] = 0 },
      variable_names = { ["x$2"] = "x" },
      scripts = {
        scratch.when_green_flag(function(self)
          self.n["x$2"] = 11
        end),
      },
    },
  },
  monitors = {
    {
      id = "var_5",
      opcode = "data_variable",
      params = { VARIABLE = "x" },
      sprite_name = "Duplicator",
      mode = "default",
      x = 5,
      y = 5,
      visible = false,
    },
    {
      id = "var_3",
      opcode = "data_variable",
      params = { VARIABLE = "score" },
      sprite_name = "Shadower",
      mode = "default",
      x = 5,
      y = 40,
      visible = false,
    },
  },
}
