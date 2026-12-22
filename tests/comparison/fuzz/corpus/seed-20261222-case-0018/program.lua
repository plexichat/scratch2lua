local scratch = require("scratch")

return scratch.project{
  name = "fuzz-20261222-18",
  stage = {},
  sprites = {
    {
      name = "Fuzzer",
      x = 0, y = 0,
      variables = { a = 2, b = 100, c = 3.14159, d = 0, s1 = "1.5", s2 = "x y", w1 = 0, w2 = 0 },
      lists = { xs = {  }, ys = { "world", 0.5, 1.5 } },
      procedures = {
        bump = {
          proccode = "bump %s",
          params = { { name = "n", type = "number", default = "" } },
          warp = true,
          body = function(self, n)
            table.insert(self.lists.xs, n)
          end,
        },
      },
      scripts = {
        scratch.when_green_flag(function(self)
          self:bump(scratch.random(-2, -3))
          self.lists.ys = {}
          table.remove(self.lists.ys, -1)
          if scratch.contains("0x10", scratch.list_contents(self.lists.xs)) then
            scratch.wait(0.05)
            self.vars.c = ("a" .. self.vars.s1)
          elseif ((scratch.list_contents(self.lists.xs) <= scratch.get("s2")) or (7 <= table.concat(self.lists.xs, " "))) then
            for i1 = 1, 2 do
              self.vars.s2 = (scratch.list_length(self.lists.ys) * scratch.list_length(self.lists.ys))
              scratch.yield()
            end
            self.vars.a = self.vars.a + scratch.round(3)
          end
          self.vars.w1 = 0
          while self.vars.w1 < 2 do
            self.vars.w1 = self.vars.w1 + 1
            self:bump(scratch.mathop("sqrt", scratch.list_index_of(self.lists.ys, self.lists.ys[0])))
            table.remove(self.lists.ys, 1)
            if ((self.vars.c == scratch.list_item(self.lists.xs, scratch.random(1, 3))) or (scratch.list_item(self.lists.xs, #self.lists.xs) >= "3.0")) then
              table.insert(self.lists.xs, -1, scratch.mathop("sqrt", scratch.list_item(self.lists.xs, 1)))
              table.remove(self.lists.ys)
              table.remove(self.lists.ys, 3)
            end
            scratch.yield()
          end
          scratch.set("d", (#self.lists.xs * #self.lists.ys))
          self.vars.w1 = 0
          repeat
            table.insert(self.lists.xs, scratch.length(scratch.get("s2")))
            self:say(table.concat(self.lists.xs, " "))
            self.vars.a = table.concat(self.lists.xs, " ")
            self.vars.w1 = self.vars.w1 + 1
            scratch.yield()
          until self.vars.w1 >= 4
          self.vars.c = (scratch.mathop("tan", self.vars.d) // (scratch.list_item(self.lists.ys, 1) * scratch.list_item(self.lists.xs, scratch.random(1, 3))))
          self.vars.a = scratch.list_contents(self.lists.xs)
        end),
      },
    },
  },
}
