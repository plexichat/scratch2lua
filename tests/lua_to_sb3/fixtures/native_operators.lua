local scratch = require("scratch")

local THRESHOLD = 2

return scratch.project{
  name = "native operators",
  stage = {},
  sprites = {
    {
      name = "Calculator",
      variables = {
        a = 0, b = 0, c = 0, d = 0, neg = 0, text = "",
        logic = 0, sum = 0, w = 0, r = 0, last = 0,
        le = 0, ne = 0, chars = 0, floor = 0,
      },
      lists = { items = { 4, 5, 6 } },
      scripts = {
        scratch.when_green_flag(function(self)
          self.vars.a = 2 + 3 * 4
          self.vars.b = (2 + 3) * 4
          self.vars.c = 7 % 4
          self.vars.d = 7 / 2
          self.vars.neg = -5
          self.vars.text = "a" .. "b"
          if 3 > THRESHOLD and not false then
            self.vars.logic = 1
          else
            self.vars.logic = 0
          end
          for i = 1, 4 do
            self.vars.sum = self.vars.sum + i
            scratch.yield()
          end
          while self.vars.w < 3 do
            self.vars.w = self.vars.w + 1
            scratch.yield()
          end
          repeat
            self.vars.r = self.vars.r + 1
            scratch.yield()
          until self.vars.r >= 3
          for i = 1, #self.lists.items do
            self.vars.last = self.lists.items[i]
            scratch.yield()
          end
          self.vars.le = 2 <= 2 and 3 >= 3
          self.vars.ne = 2 ~= 3
          self.vars.chars = #"abc"
          self.vars.floor = 7 // 2
        end),
      },
    },
  },
}
