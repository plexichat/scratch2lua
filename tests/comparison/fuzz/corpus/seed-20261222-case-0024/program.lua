local scratch = require("scratch")

return scratch.project{
  name = "fuzz-20261222-24",
  stage = {},
  sprites = {
    {
      name = "Fuzzer",
      x = 0, y = 0,
      variables = { a = 0.5, b = 7, c = 0.1, d = 1.5, s1 = "  ", s2 = "Hello", w1 = 0, w2 = 0 },
      lists = { xs = { 0 }, ys = { "5", -1 } },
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
          self:change_y((self.vars.b // #self.lists.xs))
          self:set_size((scratch.list_length(self.lists.xs) + #self.lists.ys))
          self.vars.w1 = 0
          repeat
            self.vars.w2 = 0
            while self.vars.w2 < 4 do
              self.vars.w2 = self.vars.w2 + 1
              scratch.wait(0)
              table.insert(self.lists.ys, 2, scratch.length("world"))
              scratch.yield()
            end
            self:say(scratch.letter_of(scratch.random(1, 3), scratch.get("s2")))
            self.vars.w1 = self.vars.w1 + 1
            scratch.yield()
          until self.vars.w1 >= 2
          self.vars.s2 = (scratch.list_length(self.lists.ys) - #self.lists.xs)
          self.vars.w1 = 0
          repeat
            self:set_pen_color(0x000000)
            self.vars.w2 = 0
            repeat
              self.lists.ys = {}
              table.insert(self.lists.ys, scratch.round(scratch.list_item(self.lists.ys, #self.lists.ys)))
              self.vars.s1 = scratch.random(0.5, 0.25)
              self.vars.w2 = self.vars.w2 + 1
              scratch.yield()
            until self.vars.w2 >= 2
            self.vars.d = self.vars.d + (#self.lists.ys / self.vars.b)
            self.vars.w1 = self.vars.w1 + 1
            scratch.yield()
          until self.vars.w1 >= 3
          self.vars.c = ((self.vars.c + scratch.list_index_of(self.lists.xs, -1)) + scratch.mathop("cos", scratch.list_length(self.lists.ys)))
          table.remove(self.lists.ys)
          for i1 = 1, 3 do
            self.vars.s2 = (self.vars.b // scratch.list_length(self.lists.xs))
            scratch.yield()
          end
          scratch.wait(0.1)
          self:say(scratch.list_contents(self.lists.xs))
        end),
      },
    },
  },
}
