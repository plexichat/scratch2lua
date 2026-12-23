local scratch = require("scratch")

return scratch.project{
  name = "fuzz-20261222-5",
  stage = {},
  sprites = {
    {
      name = "Fuzzer",
      x = 0, y = 0,
      variables = { a = -3, b = 5, c = 0.5, d = 0.1, s1 = "ABC", s2 = "true", w1 = 0, w2 = 0 },
      lists = { xs = {  }, ys = { "x y", "true", 2.25 } },
      procedures = {
        bump = {
          proccode = "bump %s",
          params = { { name = "n", type = "number", default = "" } },
          warp = false,
          body = function(self, n)
            self.vars.a = self.vars.a + n * 2
          end,
        },
        countdown = {
          proccode = "countdown %n",
          params = { { name = "n", type = "number", default = "0" } },
          warp = false,
          body = function(self, n)
            if n > 0 then
              self.vars.c = self.vars.c + 1
              self:countdown(n - 1)
            end
          end,
        },
        halt = {
          proccode = "halt %b",
          params = { { name = "stop", type = "boolean", default = "false" } },
          warp = true,
          body = function(self, stop)
            if stop then
              self.vars.d = self.vars.d + 1
              scratch.stop_this_script()
            end
            self.vars.d = self.vars.d + 1
          end,
        },
        spin = {
          proccode = "spin %n",
          params = { { name = "n", type = "number", default = "0" } },
          warp = true,
          body = function(self, n)
            for i = 1, n do
              self.vars.b = self.vars.b + i
            end
          end,
        },
      },
      scripts = {
        scratch.when_green_flag(function(self)
          scratch.set("d", (-(scratch.list_index_of(self.lists.xs, table.concat(self.lists.ys, " ")))))
          self.vars.w1 = 0
          repeat
            self.vars.d = ((-(#self.lists.xs)) / (self.lists.ys[2] / #self.lists.xs))
            scratch.set("b", scratch.random(-2.5, 0.25))
            self.vars.w1 = self.vars.w1 + 1
            scratch.yield()
          until self.vars.w1 >= 4
          table.insert(self.lists.xs, (#self.lists.ys / scratch.list_item(self.lists.ys, #self.lists.xs + 1)))
          if ((4 < #self.lists.ys) or true) then
            self.vars.c = ((#self.lists.ys // self.lists.xs[3]) / scratch.length("10"))
            self.vars.w1 = 0
            while self.vars.w1 < 3 do
              self.vars.w1 = self.vars.w1 + 1
              self.vars.s1 = scratch.mathop("ceiling", #self.lists.xs)
              self:create_clone("_myself_")
              scratch.yield()
            end
            self:pen_down()
          end
          self:say(table.concat(self.lists.ys, " "))
          if scratch.contains(self.vars.s1, scratch.get("s2")) then
            self:say(scratch.join(scratch.list_contents(self.lists.ys), self.vars.s2))
            self.vars.c = ((scratch.list_index_of(self.lists.xs, #self.lists.xs) + #self.lists.ys) - (-3 + scratch.list_index_of(self.lists.xs, scratch.list_contents(self.lists.ys))))
            self:countdown(5)
          end
          self:change_y(scratch.random(4, 10))
          for _ = 1, 14 do
            table.insert(self.lists.ys, "10")
            scratch.yield()
          end
        end),
        scratch.when_cloned(function(self)
          self.vars.a = self.vars.a + 1
          table.insert(self.lists.ys, "clone")
        end),
      },
    },
  },
}
