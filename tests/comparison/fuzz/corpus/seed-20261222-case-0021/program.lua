local scratch = require("scratch")

return scratch.project{
  name = "fuzz-20261222-21",
  stage = {},
  sprites = {
    {
      name = "Fuzzer",
      x = 0, y = 0,
      variables = { a = 0.1, b = 0.5, c = 5, d = 4, s1 = "5", s2 = "  ", w1 = 0, w2 = 0 },
      lists = { xs = { 2, 0.5 }, ys = { " 7 ", "" } },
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
          if (false or true) then
            scratch.yield()
            self.vars.b = (-((-(#self.lists.ys))))
            self.vars.s1 = (scratch.join(table.concat(self.lists.xs, " "), scratch.list_contents(self.lists.ys)) .. scratch.letter_of(1, "  "))
          else
            self:say(scratch.join(scratch.get("s2"), scratch.list_contents(self.lists.ys)))
            self.vars.s2 = table.concat(self.lists.xs, " ")
            if (scratch.list_contents(self.lists.ys) > self.vars.s2) then
              self.lists.xs[99] = (-(scratch.list_item(self.lists.ys, 2)))
              self.vars.c = self.vars.c + scratch.length(self.vars.s1)
              self.vars.d = table.concat(self.lists.ys, " ")
            end
          end
          scratch.yield()
          self.vars.s1 = scratch.round(scratch.list_index_of(self.lists.ys, scratch.list_item(self.lists.xs, 0)))
          self:say(scratch.letter_of(99, scratch.get("s1")))
          if (not scratch.list_contains(self.lists.ys, scratch.list_index_of(self.lists.xs, 5))) then
            self:set_pen_size(2)
          else
            scratch.wait(0.05)
          end
          table.remove(self.lists.xs)
          self:set_size(scratch.random(0, -1))
          self.lists.xs[0] = scratch.length("3.0")
          table.remove(self.lists.xs)
          self.vars.d = scratch.round(scratch.length(" 7 "))
          if scratch.contains(scratch.get("s2"), self.vars.s2) then
            self.vars.b = self.vars.b + scratch.random(0.5, 0.25)
            self:say(scratch.letter_of(scratch.random(1, 3), scratch.list_contents(self.lists.ys)))
            self:say((scratch.list_contents(self.lists.xs) .. scratch.list_contents(self.lists.ys)))
          elseif (not (scratch.get("s2") == scratch.get("s2"))) then
            self:bump((self.lists.xs[3] - self.vars.a))
            self.vars.a = self.vars.a + scratch.mathop("ln", #self.lists.ys)
          else
            if (self.vars.s2 ~= self.vars.s1) then
              scratch.change("c", (-(self.vars.c)))
            elseif ((self.lists.ys[scratch.random(1, 3)] < scratch.list_contents(self.lists.ys)) and false) then
              self.vars.b = ((#self.lists.ys - 1.5) * scratch.length(scratch.get("s2")))
              table.insert(self.lists.xs, scratch.round(self.lists.ys[1]))
            else
              self.lists.ys = {}
              scratch.change("b", (0 + #self.lists.ys))
              self:set_pen_color(0x123456)
            end
            for _ = 1, 3 do
              self.vars.c = self.vars.c + (#self.lists.ys - #self.lists.ys)
              scratch.yield()
            end
          end
          self.vars.b = ((scratch.list_item(self.lists.ys, -1) + scratch.list_item(self.lists.ys, -1)) // (#self.lists.ys % #self.lists.ys))
        end),
      },
    },
  },
}
