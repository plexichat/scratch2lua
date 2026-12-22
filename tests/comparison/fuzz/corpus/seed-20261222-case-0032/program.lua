local scratch = require("scratch")

return scratch.project{
  name = "fuzz-20261222-32",
  stage = {},
  sprites = {
    {
      name = "Fuzzer",
      x = 0, y = 0,
      variables = { a = -3, b = 2, c = 0, d = 1, s1 = "1e2", s2 = "false", w1 = 0, w2 = 0 },
      lists = { xs = { 0.5, "007" }, ys = {  } },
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
          if scratch.contains(table.concat(self.lists.xs, " "), "1.5") then
            self.vars.s1 = scratch.letter_of(99, (scratch.list_contents(self.lists.ys) .. table.concat(self.lists.xs, " ")))
          elseif ((self.vars.s1 > #self.lists.xs) and scratch.contains("ABC", scratch.get("s1"))) then
            self.vars.w1 = 0
            while self.vars.w1 < 3 do
              self.vars.w1 = self.vars.w1 + 1
              table.insert(self.lists.xs, (10 // self.vars.a))
              self.vars.d = table.concat(self.lists.ys, " ")
              self:say(table.concat(self.lists.ys, " "))
              scratch.yield()
            end
            scratch.yield()
          else
            self.vars.w1 = 0
            while self.vars.w1 < 3 do
              self.vars.w1 = self.vars.w1 + 1
              table.remove(self.lists.ys, 99)
              scratch.yield()
            end
            self.vars.s2 = scratch.round(self.lists.ys[0])
            self.vars.w1 = 0
            while self.vars.w1 < 3 do
              self.vars.w1 = self.vars.w1 + 1
              self.vars.s1 = scratch.random(-3, -1)
              table.remove(self.lists.ys)
              table.insert(self.lists.ys, (scratch.list_item(self.lists.xs, #self.lists.xs + 1) - self.lists.ys[#self.lists.xs + 1]))
              scratch.yield()
            end
          end
          self.vars.b = (scratch.round(#self.lists.xs) / (#self.lists.xs * self.vars.c))
          table.insert(self.lists.ys, (#self.lists.ys + #self.lists.ys))
          self.vars.s2 = scratch.join(scratch.letter_of(#self.lists.xs, table.concat(self.lists.xs, " ")), scratch.letter_of(#self.lists.ys, scratch.list_contents(self.lists.ys)))
          self:say(scratch.letter_of(#self.lists.ys, scratch.list_contents(self.lists.xs)))
          self:goto_xy((#self.lists.xs % 1.5), (#self.lists.xs * self.vars.b))
          table.remove(self.lists.ys)
          scratch.set("a", scratch.mathop("sqrt", scratch.list_length(self.lists.xs)))
          self.lists.ys[-1] = (-(scratch.list_length(self.lists.xs)))
          self.vars.w1 = 0
          repeat
            if (scratch.list_index_of(self.lists.xs, scratch.list_index_of(self.lists.ys, #self.lists.ys)) >= self.lists.ys[0]) then
              self:say(scratch.letter_of(99, scratch.get("s1")))
            elseif ((scratch.list_contents(self.lists.xs) <= scratch.list_item(self.lists.xs, 2)) and (2.25 <= self.vars.s2)) then
              self.vars.d = scratch.join(scratch.get("s2"), scratch.get("s2"))
              self.vars.d = self.vars.d + (-(self.lists.xs[scratch.random(1, 3)]))
            end
            scratch.set("b", (scratch.list_index_of(self.lists.xs, scratch.list_contents(self.lists.xs)) // self.lists.ys[99]))
            self.vars.w1 = self.vars.w1 + 1
            scratch.yield()
          until self.vars.w1 >= 2
          self.lists.ys[-1] = (self.lists.xs[1] + self.lists.xs[-1])
        end),
      },
    },
  },
}
