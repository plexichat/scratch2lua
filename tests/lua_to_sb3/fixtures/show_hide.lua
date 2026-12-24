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
          self.vars.local_score = 1
        end),
      },
    },
  },
}
