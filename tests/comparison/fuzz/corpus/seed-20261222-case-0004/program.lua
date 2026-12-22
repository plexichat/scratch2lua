local scratch = require("scratch")

return scratch.project{
  name = "fuzz-20261222-4",
  stage = {},
  sprites = {
    {
      name = "Fuzzer",
      x = 0, y = 0,
      variables = { a = 3, b = 7, c = 3.14159, d = -3, s1 = "0x10", s2 = "a", w1 = 0, w2 = 0 },
      lists = { xs = {  }, ys = { 100, 0 } },
      procedures = {
        bump = {
          proccode = "bump %s",
          params = { { name = "n", type = "number", default = "" } },
          warp = false,
          body = function(self, n)
            self.vars.b = self.vars.b - n
          end,
        },
      },
      scripts = {
        scratch.when_green_flag(function(self)
          self.vars.w1 = 0
          while self.vars.w1 < 4 do
            self.vars.w1 = self.vars.w1 + 1
            self.vars.c = ("world" .. table.concat(self.lists.xs, " "))
            scratch.yield()
          end
          self:say((table.concat(self.lists.xs, " ") .. scratch.letter_of(2, scratch.get("s2"))))
          self.vars.w1 = 0
          while self.vars.w1 < 4 do
            self.vars.w1 = self.vars.w1 + 1
            self.vars.b = ((2 // scratch.list_item(self.lists.xs, #self.lists.xs)) // (self.vars.c / self.lists.ys[2]))
            scratch.change("b", (self.vars.c - scratch.list_length(self.lists.ys)))
            scratch.yield()
          end
          self.vars.s2 = scratch.list_contents(self.lists.xs)
          self.vars.a = scratch.round((scratch.list_index_of(self.lists.ys, table.concat(self.lists.xs, " ")) // self.lists.xs[#self.lists.xs + 1]))
          self.vars.w1 = 0
          while self.vars.w1 < 2 do
            self.vars.w1 = self.vars.w1 + 1
            self:pen_down()
            scratch.yield()
          end
          self.vars.w1 = 0
          while self.vars.w1 < 4 do
            self.vars.w1 = self.vars.w1 + 1
            self:say(scratch.join(scratch.join(table.concat(self.lists.ys, " "), scratch.get("s1")), scratch.letter_of(99, self.vars.s1)))
            scratch.yield()
            self.vars.a = self.vars.a + scratch.mathop("sqrt", #self.lists.xs)
            scratch.yield()
          end
          self:say(scratch.list_contents(self.lists.ys))
        end),
      },
    },
  },
}
