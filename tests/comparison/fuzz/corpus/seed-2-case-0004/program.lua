local scratch = require("scratch")

return scratch.project{
  name = "fuzz-2-4",
  stage = {},
  sprites = {
    {
      name = "Fuzzer",
      x = 0, y = 0,
      variables = { a = -1, b = 0, c = 0.1, d = 3.14159, s1 = "abc", s2 = "true", w1 = 0, w2 = 0 },
      lists = { xs = { "1.5" }, ys = { "a" } },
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
          table.remove(self.lists.xs)
          self.vars.s2 = scratch.letter_of(99, table.concat(self.lists.ys, " "))
          self.vars.d = ((#self.lists.xs // self.vars.a) - (self.lists.ys[99] / scratch.list_item(self.lists.ys, scratch.random(1, 3))))
          self.vars.w1 = 0
          while self.vars.w1 < 2 do
            self.vars.w1 = self.vars.w1 + 1
            self.lists.xs[#self.lists.ys] = scratch.round(#self.lists.xs)
            scratch.yield()
          end
          self.vars.a = ((scratch.list_item(self.lists.xs, 3) * scratch.list_index_of(self.lists.ys, "007")) % (self.vars.b % scratch.list_item(self.lists.ys, 99)))
          self.vars.a = scratch.round((self.lists.xs[2] % self.vars.d))
          self.vars.b = scratch.random(1.5, 0.25)
          self.lists.xs[-1] = scratch.round(#self.lists.xs)
          self.vars.w1 = 0
          repeat
            self.visible = false
            self.vars.s1 = (table.concat(self.lists.xs, " ") .. ("x y" .. table.concat(self.lists.ys, " ")))
            self:bump((self.lists.xs[0] / self.vars.a))
            self.vars.w1 = self.vars.w1 + 1
            scratch.yield()
          until self.vars.w1 >= 3
          self.lists.xs[#self.lists.ys] = scratch.join(scratch.list_contents(self.lists.ys), table.concat(self.lists.ys, " "))
          table.insert(self.lists.xs, (self.lists.xs[3] + self.vars.a))
          self:say(scratch.join(scratch.join("  ", self.vars.s1), table.concat(self.lists.xs, " ")))
          self:say(scratch.letter_of(#self.lists.xs, scratch.join(scratch.get("s2"), scratch.get("s2"))))
        end),
      },
    },
  },
}
