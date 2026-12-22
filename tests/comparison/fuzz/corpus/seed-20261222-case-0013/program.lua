local scratch = require("scratch")

return scratch.project{
  name = "fuzz-20261222-13",
  stage = {},
  sprites = {
    {
      name = "Fuzzer",
      x = 0, y = 0,
      variables = { a = 0.5, b = 2.25, c = -3, d = 4, s1 = " 7 ", s2 = "007", w1 = 0, w2 = 0 },
      lists = { xs = {  }, ys = {  } },
      procedures = {
        bump = {
          proccode = "bump %s",
          params = { { name = "n", type = "number", default = "" } },
          warp = true,
          body = function(self, n)
            self.vars.a = self.vars.a + n * 2
          end,
        },
      },
      scripts = {
        scratch.when_green_flag(function(self)
          self.y = (-(scratch.list_index_of(self.lists.ys, scratch.list_item(self.lists.xs, 1))))
          self.vars.c = scratch.letter_of(-1, "")
          if (self.vars.s1 > scratch.list_contents(self.lists.xs)) then
            if (scratch.contains("x y", scratch.list_contents(self.lists.ys)) or false) then
              scratch.wait(0.05)
              self.vars.c = self.vars.c + (self.vars.a + #self.lists.xs)
              table.remove(self.lists.xs, #self.lists.xs + 1)
            else
              self.vars.d = ((scratch.list_index_of(self.lists.xs, scratch.list_contents(self.lists.ys)) / #self.lists.ys) % (scratch.list_item(self.lists.xs, #self.lists.xs) % self.vars.c))
            end
            self.vars.c = scratch.join(scratch.get("s2"), self.vars.s2)
          elseif (self.vars.s2 > "-2") then
            self:say(table.concat(self.lists.ys, " "))
          end
          self:say(scratch.list_contents(self.lists.ys))
          if ((table.concat(self.lists.xs, " ") <= scratch.get("s2")) or false) then
            self:say(("0x10" .. table.concat(self.lists.xs, " ")))
            scratch.wait(0.05)
            self.vars.a = self.vars.a + (-(scratch.list_length(self.lists.ys)))
          end
          self:bump((scratch.list_item(self.lists.xs, 1) // self.vars.a))
          table.insert(self.lists.xs, #self.lists.xs, scratch.list_contents(self.lists.xs))
          self.vars.a = self.vars.a + (self.lists.ys[0] / scratch.list_item(self.lists.xs, #self.lists.xs + 1))
          for _ = 1, 3 do
            if (false or (scratch.list_length(self.lists.ys) == scratch.list_item(self.lists.ys, #self.lists.xs))) then
              scratch.change("d", scratch.random(-2.5, 2.5))
            else
              self:bump((self.lists.ys[#self.lists.xs] + 7))
              self.vars.d = self.vars.d + (-(self.lists.ys[#self.lists.xs + 1]))
              self:bump(scratch.random(1, 5))
            end
            scratch.yield()
          end
          self.lists.ys[2] = (self.lists.xs[-1] // scratch.list_item(self.lists.ys, scratch.random(1, 3)))
          if (true or (self.vars.s1 <= self.vars.s1)) then
            self.vars.w1 = 0
            repeat
              table.remove(self.lists.ys, 0)
              self.vars.a = (scratch.get("s2") .. self.vars.s2)
              self:set_size(scratch.round(self.lists.xs[#self.lists.ys]))
              self.vars.w1 = self.vars.w1 + 1
              scratch.yield()
            until self.vars.w1 >= 4
          else
            self.x = scratch.random(-5, 4)
            if (not true) then
              self.vars.d = self.vars.d + (scratch.list_length(self.lists.ys) // self.vars.b)
            end
          end
          scratch.change("a", (scratch.list_index_of(self.lists.xs, self.vars.s1) % scratch.list_item(self.lists.xs, -1)))
          self.lists.ys = {}
        end),
      },
    },
  },
}
