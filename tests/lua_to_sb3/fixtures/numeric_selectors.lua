local scratch = require("scratch")

return scratch.project{
  name = "numeric selectors",
  stage = {
    costumes = { "2", "1" },
    variables = { after_num = 0, after_str = 0, after_num2 = 0 },
    scripts = {
      scratch.when_green_flag(function(stage)
        stage:switch_backdrop(2)
        stage.vars.after_num = stage.backdrop_number
        stage:switch_backdrop("2")
        stage.vars.after_str = stage.backdrop_number
        stage:switch_backdrop(2)
        stage.vars.after_num2 = stage.backdrop_number
      end),
    },
  },
  sprites = {
    {
      name = "Picker",
      costumes = { "2", "1" },
      variables = { after_num = 0, after_str = 0, after_num2 = 0 },
      scripts = {
        scratch.when_green_flag(function(self)
          self:switch_costume(2)
          self.vars.after_num = self.costume_number
          self:switch_costume("2")
          self.vars.after_str = self.costume_number
          self:switch_costume(2)
          self.vars.after_num2 = self.costume_number
        end),
      },
    },
  },
}
