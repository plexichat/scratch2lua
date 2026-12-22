local scratch = require("scratch")

return scratch.project{
  name = "error pairs",
  stage = {},
  sprites = {
    {
      name = "Bad",
      lists = { items = { 1, 2 } },
      scripts = {
        scratch.when_green_flag(function(self)
          for k, v in pairs(self.lists.items) do
            scratch.yield()
          end
        end),
      },
    },
  },
}
