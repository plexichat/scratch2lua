local scratch = require("scratch")

return scratch.project{
  name = "fuzz-20261222-31",
  stage = {},
  sprites = {
    {
      name = "Fuzzer",
      x = 0, y = 0,
      variables = { a = 7, b = 1, c = 100, d = 3.14159, s1 = "5", s2 = "10", w1 = 0, w2 = 0 },
      lists = { xs = { 4 }, ys = {  } },
      procedures = {
        bump = {
          proccode = "bump %s",
          params = { { name = "n", type = "number", default = "" } },
          warp = false,
          body = function(self, n)
            self.vars.c = self.vars.c + n
          end,
        },
      },
      scripts = {
        scratch.when_green_flag(function(self)
          self.vars.c = table.concat(self.lists.ys, " ")
          self:change_x((self.lists.ys[#self.lists.ys] % self.lists.ys[#self.lists.xs + 1]))
          self:say(scratch.list_contents(self.lists.ys))
          self.vars.c = self.vars.c + (-(scratch.list_index_of(self.lists.xs, scratch.list_contents(self.lists.xs))))
          table.insert(self.lists.xs, (scratch.list_item(self.lists.xs, 3) - self.vars.a))
          if (scratch.list_item(self.lists.xs, 2) == self.lists.xs[2]) then
            self:pen_down()
            self.vars.s2 = (#self.lists.ys / self.vars.d)
          else
            self.vars.w1 = 0
            repeat
              table.insert(self.lists.xs, 0, (scratch.list_index_of(self.lists.xs, scratch.list_index_of(self.lists.ys, table.concat(self.lists.xs, " "))) + #self.lists.xs))
              self.vars.w1 = self.vars.w1 + 1
              scratch.yield()
            until self.vars.w1 >= 4
            self.vars.d = (-(scratch.round(self.lists.xs[-1])))
          end
          scratch.change("c", (-(scratch.list_item(self.lists.ys, #self.lists.xs))))
          self.vars.b = (scratch.round(3) // (#self.lists.ys / scratch.list_item(self.lists.xs, #self.lists.xs)))
          for _ = 1, 2 do
            self:stamp()
            scratch.yield()
          end
          self:say(scratch.list_contents(self.lists.ys))
        end),
      },
    },
  },
}
