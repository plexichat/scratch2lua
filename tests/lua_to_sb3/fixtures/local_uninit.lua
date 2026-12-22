local scratch = require("scratch")

return scratch.project{
  name = "local without initializer",
  stage = {},
  sprites = {
    {
      name = "Uninit",
      variables = { value = 0, text = "", flag = 0 },
      scripts = {
        scratch.when_green_flag(function(self)
          local x
          local y
          x = 4
          y = x * 2
          self.vars.value = y
          local s
          s = "ok"
          self.vars.text = s
          local z
          if z == nil then
            self.vars.flag = 1
          end
        end),
      },
    },
  },
}
