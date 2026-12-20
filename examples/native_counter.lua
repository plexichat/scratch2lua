-- A small native-Lua Scratch project used by the integration tests.
-- It exercises: green-flag hat, native repeat loop with scratch.yield(),
-- sprite property write, direct variable access, a custom block call, a list,
-- a say bubble and a method call.
local scratch = require("scratch")

return scratch.project{
  name = "Native counter",
  fps = 30,
  stage = {
    costumes = { { name = "backdrop1" } },
    sounds = {},
    variables = {},
    lists = {},
  },
  sprites = {
    {
      name = "Sprite1",
      x = 0, y = 0, direction = 90, size = 100, visible = true,
      rotation_style = "all around", layer_order = 1,
      costumes = { { name = "costume1" } },
      sounds = {},
      variables = { score = 0 },
      lists = { items = { 1, 2, 3 } },
      procedures = {
        bump = {
          proccode = "bump %s",
          params = { { name = "n", type = "number", default = "" } },
          warp = false,
          body = function(self, n)
            self.vars.score = self.vars.score + n
          end,
        },
      },
      scripts = {
        scratch.when_green_flag(function(self)
          self.vars.score = 0
          for _ = 1, 10 do
            self:move(10)
            self:bump(1)
            scratch.yield()
          end
          table.insert(self.lists.items, 4)
          self:say("done " .. self.vars.score)
        end),
      },
    },
  },
}
