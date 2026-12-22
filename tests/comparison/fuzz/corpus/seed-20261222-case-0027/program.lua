local scratch = require("scratch")

return scratch.project{
  name = "fuzz-20261222-27",
  stage = {},
  sprites = {
    {
      name = "Fuzzer",
      x = 0, y = 0,
      variables = { a = 3.14159, b = 3, c = 0.1, d = 0.1, s1 = "true", s2 = "true", w1 = 0, w2 = 0 },
      lists = { xs = {  }, ys = { -1, "true" } },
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
          scratch.wait(0)
          self:say(scratch.list_contents(self.lists.xs))
          self.vars.a = scratch.mathop("ceiling", (self.lists.ys[99] % scratch.list_item(self.lists.xs, 0)))
          self:say(scratch.join((scratch.get("s2") .. table.concat(self.lists.ys, " ")), scratch.letter_of(#self.lists.xs, scratch.list_contents(self.lists.ys))))
          scratch.set("c", (scratch.list_length(self.lists.xs) - scratch.list_index_of(self.lists.xs, "1.5")))
          self.visible = true
          if (scratch.get("s1") ~= self.vars.s2) then
            self.vars.w1 = 0
            repeat
              scratch.set("b", scratch.random(0.5, 0.25))
              self:turn_left((#self.lists.ys // 3))
              self.vars.d = self.vars.d + (self.lists.ys[99] - #self.lists.xs)
              self.vars.w1 = self.vars.w1 + 1
              scratch.yield()
            until self.vars.w1 >= 2
          else
            scratch.yield()
            scratch.set("d", scratch.length(scratch.get("s1")))
          end
          table.remove(self.lists.xs)
          self.vars.w1 = 0
          while self.vars.w1 < 4 do
            self.vars.w1 = self.vars.w1 + 1
            table.remove(self.lists.xs)
            self.vars.s1 = scratch.join(scratch.join(scratch.list_contents(self.lists.ys), table.concat(self.lists.xs, " ")), scratch.join("true", table.concat(self.lists.ys, " ")))
            if (scratch.list_contains(self.lists.xs, self.lists.ys[#self.lists.ys]) and scratch.list_contains(self.lists.xs, scratch.list_length(self.lists.ys))) then
              table.insert(self.lists.ys, 1, scratch.random(0.5, 0.25))
              self.vars.s1 = scratch.join((scratch.list_contents(self.lists.ys) .. scratch.list_contents(self.lists.xs)), table.concat(self.lists.ys, " "))
            else
              self.lists.ys[99] = (scratch.list_length(self.lists.ys) + #self.lists.ys)
              self.lists.xs = {}
            end
            scratch.yield()
          end
          self.vars.w1 = 0
          while self.vars.w1 < 2 do
            self.vars.w1 = self.vars.w1 + 1
            self.lists.xs = {}
            self.vars.w2 = 0
            repeat
              table.remove(self.lists.ys, #self.lists.ys)
              self.vars.s1 = (10 // scratch.list_length(self.lists.ys))
              self.vars.c = self.vars.c + (#self.lists.xs % scratch.list_length(self.lists.xs))
              self.vars.w2 = self.vars.w2 + 1
              scratch.yield()
            until self.vars.w2 >= 3
            scratch.yield()
          end
          self.vars.w1 = 0
          repeat
            if (not scratch.list_contains(self.lists.xs, scratch.get("s2"))) then
              self.vars.s2 = (7 % self.vars.b)
            else
              self:bump(scratch.random(-4, -2))
              self:goto_xy((scratch.list_length(self.lists.xs) * scratch.list_length(self.lists.ys)), (-(self.vars.b)))
              self.vars.c = ("ABC" .. scratch.list_contents(self.lists.ys))
            end
            self.lists.xs = {}
            self.vars.w1 = self.vars.w1 + 1
            scratch.yield()
          until self.vars.w1 >= 2
        end),
      },
    },
  },
}
