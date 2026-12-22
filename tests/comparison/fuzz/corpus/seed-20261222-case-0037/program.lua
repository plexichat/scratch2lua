local scratch = require("scratch")

return scratch.project{
  name = "fuzz-20261222-37",
  stage = {},
  sprites = {
    {
      name = "Fuzzer",
      x = 0, y = 0,
      variables = { a = 10, b = 0.1, c = 10, d = 3.14159, s1 = "007", s2 = "3.0", w1 = 0, w2 = 0 },
      lists = { xs = { 7, 5 }, ys = { 100, -3, "Hello" } },
      procedures = {
        bump = {
          proccode = "bump %s",
          params = { { name = "n", type = "number", default = "" } },
          warp = true,
          body = function(self, n)
            self.vars.c = self.vars.c + n
          end,
        },
      },
      scripts = {
        scratch.when_green_flag(function(self)
          table.insert(self.lists.xs, 0, scratch.join("0x10", scratch.get("s1")))
          self.vars.s2 = (table.concat(self.lists.ys, " ") .. (table.concat(self.lists.xs, " ") .. scratch.list_contents(self.lists.ys)))
          for _ = 1, 3 do
            self.vars.s1 = (scratch.list_length(self.lists.ys) % self.vars.c)
            self:pen_clear()
            self.lists.xs[1] = (self.lists.xs[0] // self.lists.xs[scratch.random(1, 3)])
            scratch.yield()
          end
          self:pen_clear()
          table.insert(self.lists.ys, #self.lists.xs, scratch.random(-2.5, 4.75))
          self.vars.c = table.concat(self.lists.ys, " ")
          self.vars.w1 = 0
          repeat
            self.vars.w2 = 0
            repeat
              self:turn_left(scratch.random(3, 5))
              self.vars.b = (scratch.list_contents(self.lists.xs) .. scratch.list_contents(self.lists.ys))
              self.vars.b = self.vars.b + (-(scratch.list_index_of(self.lists.ys, scratch.list_contents(self.lists.ys))))
              self.vars.w2 = self.vars.w2 + 1
              scratch.yield()
            until self.vars.w2 >= 3
            self.vars.w1 = self.vars.w1 + 1
            scratch.yield()
          until self.vars.w1 >= 4
          for _ = 1, 2 do
            self.vars.a = (scratch.mathop("floor", self.vars.d) - (1.5 % #self.lists.ys))
            if ((self.lists.ys[3] == #self.lists.xs) and false) then
              table.remove(self.lists.xs)
              self.vars.s1 = scratch.letter_of(scratch.random(1, 3), (scratch.get("s1") .. self.vars.s1))
            elseif (not (scratch.get("s1") <= "3.0")) then
              self.vars.d = scratch.join(scratch.get("s2"), scratch.list_contents(self.lists.xs))
            else
              self.lists.xs = {}
            end
            self.vars.w2 = 0
            repeat
              scratch.yield()
              self.vars.a = table.concat(self.lists.xs, " ")
              table.insert(self.lists.ys, (self.vars.s1 .. scratch.list_contents(self.lists.xs)))
              self.vars.w2 = self.vars.w2 + 1
              scratch.yield()
            until self.vars.w2 >= 3
            scratch.yield()
          end
          self.vars.w1 = 0
          repeat
            self.vars.d = (-((self.lists.xs[#self.lists.xs] / self.lists.ys[#self.lists.ys])))
            table.insert(self.lists.ys, (scratch.list_item(self.lists.ys, 3) // #self.lists.ys))
            self.vars.w2 = 0
            repeat
              scratch.change("a", (scratch.list_length(self.lists.xs) // self.lists.ys[scratch.random(1, 3)]))
              self.vars.w2 = self.vars.w2 + 1
              scratch.yield()
            until self.vars.w2 >= 3
            self.vars.w1 = self.vars.w1 + 1
            scratch.yield()
          until self.vars.w1 >= 4
          self.vars.s1 = (scratch.letter_of(1, self.vars.s1) .. scratch.list_contents(self.lists.xs))
          self.vars.w1 = 0
          while self.vars.w1 < 3 do
            self.vars.w1 = self.vars.w1 + 1
            table.insert(self.lists.xs, scratch.random(1, 3), (#self.lists.ys / #self.lists.xs))
            self.vars.a = scratch.random(-2.5, 2.5)
            scratch.yield()
          end
          for _ = 1, 4 do
            self:change_y((scratch.list_index_of(self.lists.ys, scratch.list_length(self.lists.xs)) - scratch.list_length(self.lists.ys)))
            self:bump((#self.lists.xs - scratch.list_length(self.lists.ys)))
            self.vars.s2 = (#self.lists.xs // scratch.list_index_of(self.lists.xs, 0.5))
            scratch.yield()
          end
        end),
      },
    },
  },
}
