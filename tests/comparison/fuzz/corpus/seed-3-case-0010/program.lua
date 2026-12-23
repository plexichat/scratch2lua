local scratch = require("scratch")

return scratch.project{
  name = "fuzz-3-10",
  stage = {},
  sprites = {
    {
      name = "Fuzzer",
      x = 0, y = 0,
      variables = { a = 100, b = 0, c = 1.5, d = 1, s1 = "-2", s2 = "a", w1 = 0, w2 = 0 },
      lists = { xs = { "hello world" }, ys = { "007", 5 } },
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
          for i1 = 1, 2 do
            scratch.set("d", scratch.length(self.vars.s2))
            table.remove(self.lists.ys, scratch.random(1, 3))
            scratch.yield()
          end
          self.vars.c = scratch.mathop("10 ^", (#self.lists.ys / #self.lists.xs))
          self.vars.d = ((scratch.list_index_of(self.lists.xs, #self.lists.ys) % #self.lists.ys) / (-(scratch.list_item(self.lists.ys, scratch.random(1, 3)))))
          self.vars.s1 = scratch.list_contents(self.lists.ys)
          if (self.vars.d < 0.5) then
            self.vars.w1 = 0
            repeat
              self.vars.s2 = (#self.lists.xs // #self.lists.xs)
              self.vars.s2 = scratch.random(-1, 2)
              self:turn_right(scratch.random(-2, 2))
              self.vars.w1 = self.vars.w1 + 1
              scratch.yield()
            until self.vars.w1 >= 4
            self.vars.w1 = 0
            while self.vars.w1 < 4 do
              self.vars.w1 = self.vars.w1 + 1
              table.remove(self.lists.xs)
              self:bump(scratch.round(scratch.list_index_of(self.lists.ys, scratch.list_length(self.lists.ys))))
              scratch.yield()
            end
          else
            self.vars.w1 = 0
            repeat
              self:say(("-2" .. "3.0"))
              self.vars.s1 = (scratch.list_contents(self.lists.xs) .. (scratch.list_contents(self.lists.xs) .. table.concat(self.lists.xs, " ")))
              table.insert(self.lists.ys, scratch.random(1, 3), (-(scratch.list_index_of(self.lists.xs, self.vars.b))))
              self.vars.w1 = self.vars.w1 + 1
              scratch.yield()
            until self.vars.w1 >= 4
            if (7 == self.lists.ys[#self.lists.xs]) then
              self.vars.s2 = scratch.mathop("log", self.vars.b)
            elseif (not (5 >= table.concat(self.lists.xs, " "))) then
              table.remove(self.lists.xs)
            end
            self:change_x(scratch.round(100))
          end
          self.vars.s2 = scratch.round(self.vars.a)
          if ("false" > table.concat(self.lists.ys, " ")) then
            scratch.change("b", scratch.random(5, -2))
            self:say(scratch.join(("false" .. self.vars.s1), scratch.letter_of(2, scratch.list_contents(self.lists.xs))))
          elseif scratch.contains(self.vars.s1, "hello world") then
            if (not scratch.contains("Hello", table.concat(self.lists.ys, " "))) then
              table.remove(self.lists.xs)
            elseif ((self.vars.b > self.vars.s1) or (scratch.get("s1") ~= scratch.list_contents(self.lists.xs))) then
              self.lists.xs[1] = scratch.letter_of(#self.lists.xs + 1, table.concat(self.lists.ys, " "))
              self.vars.c = scratch.letter_of(#self.lists.xs + 1, self.vars.s1)
            else
              self:say(scratch.letter_of(#self.lists.xs + 1, scratch.list_contents(self.lists.ys)))
              self.lists.ys = {}
            end
          end
          self.vars.c = ((-(0.5)) - (#self.lists.ys + self.vars.a))
          self.lists.xs[-1] = scratch.length(table.concat(self.lists.xs, " "))
          self.vars.s1 = table.concat(self.lists.ys, " ")
          self.vars.d = ((scratch.list_index_of(self.lists.ys, scratch.list_length(self.lists.ys)) / 10) % scratch.length(self.vars.s2))
          table.remove(self.lists.ys)
          scratch.yield()
          if (("1e2" > scratch.list_index_of(self.lists.ys, #self.lists.ys)) and scratch.list_contains(self.lists.xs, scratch.list_index_of(self.lists.ys, scratch.list_index_of(self.lists.ys, self.lists.ys[0])))) then
            self.vars.s2 = (scratch.letter_of(#self.lists.ys, scratch.get("s1")) .. scratch.letter_of(0, table.concat(self.lists.xs, " ")))
            self:say((scratch.list_contents(self.lists.ys) .. scratch.list_contents(self.lists.ys)))
            self.vars.w1 = 0
            repeat
              self.vars.b = scratch.list_contents(self.lists.ys)
              self.vars.w1 = self.vars.w1 + 1
              scratch.yield()
            until self.vars.w1 >= 4
          else
            self.vars.s1 = scratch.random(-4, -3)
            self:say(((table.concat(self.lists.xs, " ") .. table.concat(self.lists.xs, " ")) .. (table.concat(self.lists.xs, " ") .. scratch.list_contents(self.lists.xs))))
          end
        end),
      },
    },
  },
}
