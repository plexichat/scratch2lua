local scratch = require("scratch")

return scratch.project{
  name = "fuzz-20261222-10",
  stage = {},
  sprites = {
    {
      name = "Fuzzer",
      x = 0, y = 0,
      variables = { a = 0.5, b = 3, c = 0, d = 3, s1 = "5", s2 = "-2", w1 = 0, w2 = 0 },
      lists = { xs = { "", 2.25 }, ys = {  } },
      procedures = {
        bump = {
          proccode = "bump %s",
          params = { { name = "n", type = "number", default = "" } },
          warp = false,
          body = function(self, n)
            self.vars.a = self.vars.a + n * 2
          end,
        },
      },
      scripts = {
        scratch.when_green_flag(function(self)
          scratch.wait(0.1)
          table.remove(self.lists.ys)
          self:say((scratch.list_contents(self.lists.xs) .. table.concat(self.lists.ys, " ")))
          self:set_size(scratch.mathop("e ^", #self.lists.ys))
          self.vars.s2 = (-(scratch.list_index_of(self.lists.xs, #self.lists.xs)))
          table.insert(self.lists.ys, 2, (2.25 / scratch.list_item(self.lists.ys, scratch.random(1, 3))))
          self.lists.xs[#self.lists.xs] = scratch.mathop("e ^", self.vars.b)
          self.vars.d = scratch.random(-5, -4)
          self.vars.w1 = 0
          repeat
            if (scratch.contains("  ", self.vars.s1) or (self.vars.c == scratch.list_index_of(self.lists.xs, #self.lists.ys))) then
              self.direction = scratch.round(scratch.list_item(self.lists.ys, #self.lists.xs + 1))
              self.direction = (self.lists.xs[3] + #self.lists.ys)
            else
              self:bump((-(scratch.list_length(self.lists.ys))))
              self.vars.s2 = scratch.mathop("sqrt", scratch.list_item(self.lists.xs, 0))
            end
            self.vars.w1 = self.vars.w1 + 1
            scratch.yield()
          until self.vars.w1 >= 4
          if (self.vars.s2 ~= self.vars.s2) then
            self:bump((#self.lists.ys % self.lists.ys[2]))
            self.vars.c = scratch.round(scratch.mathop("sqrt", self.lists.xs[#self.lists.ys]))
            self.lists.ys[#self.lists.xs + 1] = (2 * scratch.list_length(self.lists.xs))
          elseif (scratch.list_contents(self.lists.ys) < table.concat(self.lists.ys, " ")) then
            self.vars.w1 = 0
            while self.vars.w1 < 4 do
              self.vars.w1 = self.vars.w1 + 1
              scratch.change("b", scratch.mathop("floor", #self.lists.ys))
              self.vars.c = self.vars.c + scratch.round(-1)
              scratch.yield()
            end
          end
        end),
      },
    },
  },
}
