local scratch = require("scratch")

return scratch.project{
  name = "fuzz-20261222-3",
  stage = {},
  sprites = {
    {
      name = "Fuzzer",
      x = 0, y = 0,
      variables = { a = 3, b = 7, c = -1, d = -1, s1 = "hello world", s2 = "10", w1 = 0, w2 = 0 },
      lists = { xs = { "10" }, ys = { 0.1, 0.5, -1 } },
      procedures = {
        bump = {
          proccode = "bump %s",
          params = { { name = "n", type = "number", default = "" } },
          warp = false,
          body = function(self, n)
            table.insert(self.lists.xs, n)
          end,
        },
      },
      scripts = {
        scratch.when_green_flag(function(self)
          scratch.change("a", (#self.lists.xs % scratch.list_item(self.lists.xs, #self.lists.xs + 1)))
          self.vars.d = scratch.mathop("log", (-(self.vars.b)))
          self.vars.c = (scratch.get("s2") .. table.concat(self.lists.ys, " "))
          self.vars.w1 = 0
          while self.vars.w1 < 4 do
            self.vars.w1 = self.vars.w1 + 1
            table.remove(self.lists.ys)
            scratch.yield()
          end
          table.insert(self.lists.ys, scratch.random(0.5, 2.5))
          table.insert(self.lists.xs, (scratch.list_contents(self.lists.xs) .. scratch.list_contents(self.lists.xs)))
          self.vars.d = (-(scratch.round(self.vars.a)))
          if ((self.lists.ys[#self.lists.xs] == self.lists.xs[99]) and false) then
            self.vars.a = scratch.length((scratch.get("s2") .. table.concat(self.lists.ys, " ")))
            table.insert(self.lists.ys, scratch.random(1, 3), (scratch.list_index_of(self.lists.ys, "-2") // #self.lists.xs))
          end
          self.vars.b = ((#self.lists.ys * scratch.list_length(self.lists.xs)) % (1 * self.lists.ys[99]))
          self.vars.w1 = 0
          while self.vars.w1 < 2 do
            self.vars.w1 = self.vars.w1 + 1
            self.direction = (self.lists.xs[2] // scratch.list_item(self.lists.xs, 99))
            if (not (self.vars.s1 <= self.vars.d)) then
              self:pen_up()
            end
            self.vars.a = self.vars.a + scratch.length(scratch.list_contents(self.lists.ys))
            scratch.yield()
          end
          self.lists.xs = {}
          table.insert(self.lists.xs, scratch.length(scratch.get("s1")))
        end),
      },
    },
  },
}
