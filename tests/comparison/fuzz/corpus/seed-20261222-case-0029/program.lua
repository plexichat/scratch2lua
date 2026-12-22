local scratch = require("scratch")

return scratch.project{
  name = "fuzz-20261222-29",
  stage = {},
  sprites = {
    {
      name = "Fuzzer",
      x = 0, y = 0,
      variables = { a = 2.25, b = 3, c = 0, d = 1.5, s1 = "0x10", s2 = "false", w1 = 0, w2 = 0 },
      lists = { xs = { -3, "1.5", -1 }, ys = {  } },
      procedures = {
        bump = {
          proccode = "bump %s",
          params = { { name = "n", type = "number", default = "" } },
          warp = false,
          body = function(self, n)
            self.vars.a = self.vars.a + n * 2
          end,
        },
      },
      scripts = {
        scratch.when_green_flag(function(self)
          table.insert(self.lists.ys, #self.lists.xs + 1, ("-2" .. self.vars.s1))
          if (scratch.list_item(self.lists.ys, 99) <= 3) then
            self.vars.s2 = scratch.join(scratch.letter_of(-1, scratch.list_contents(self.lists.ys)), (table.concat(self.lists.xs, " ") .. self.vars.s1))
            table.insert(self.lists.ys, 1, (#self.lists.ys // #self.lists.ys))
            self.vars.w1 = 0
            repeat
              self:set_pen_color(0xFFFFFF)
              self:bump((#self.lists.xs * #self.lists.ys))
              self.vars.w1 = self.vars.w1 + 1
              scratch.yield()
            until self.vars.w1 >= 2
          elseif (scratch.get("s1") == scratch.list_contents(self.lists.xs)) then
            self.vars.b = ((self.vars.a + self.lists.xs[#self.lists.ys]) - scratch.length(scratch.list_contents(self.lists.xs)))
            scratch.change("d", scratch.length(scratch.list_contents(self.lists.xs)))
            if (scratch.list_length(self.lists.xs) <= self.vars.b) then
              self.vars.s2 = (scratch.join(self.vars.s1, scratch.get("s2")) .. table.concat(self.lists.xs, " "))
              self.lists.xs[0] = scratch.random(3, -1)
              self:set_size((scratch.list_index_of(self.lists.xs, #self.lists.xs) * scratch.list_length(self.lists.xs)))
            elseif (self.lists.xs[#self.lists.xs + 1] > self.vars.d) then
              self.vars.d = (scratch.list_contents(self.lists.ys) .. self.vars.s2)
            else
              self:say(scratch.join("false", table.concat(self.lists.ys, " ")))
              self.vars.s1 = (scratch.letter_of(2, table.concat(self.lists.ys, " ")) .. (scratch.get("s2") .. scratch.get("s1")))
            end
          else
            self:say((scratch.letter_of(99, table.concat(self.lists.xs, " ")) .. scratch.join(table.concat(self.lists.ys, " "), table.concat(self.lists.ys, " "))))
            scratch.yield()
          end
          self:say(scratch.list_contents(self.lists.ys))
          self.lists.ys = {}
          self.lists.xs[2] = (#self.lists.xs // #self.lists.xs)
          if ((self.vars.s2 > scratch.list_contents(self.lists.xs)) and false) then
            self.vars.w1 = 0
            repeat
              table.insert(self.lists.ys, 3, (scratch.list_index_of(self.lists.ys, self.lists.xs[#self.lists.xs]) / #self.lists.xs))
              self.vars.c = (scratch.list_contents(self.lists.ys) .. table.concat(self.lists.ys, " "))
              self.lists.ys = {}
              self.vars.w1 = self.vars.w1 + 1
              scratch.yield()
            until self.vars.w1 >= 4
            self.vars.w1 = 0
            repeat
              table.insert(self.lists.xs, #self.lists.ys, table.concat(self.lists.ys, " "))
              table.insert(self.lists.ys, scratch.mathop("ln", scratch.list_item(self.lists.ys, 3)))
              self.vars.d = self.vars.d + scratch.length(scratch.get("s1"))
              self.vars.w1 = self.vars.w1 + 1
              scratch.yield()
            until self.vars.w1 >= 3
            self:turn_left((scratch.list_length(self.lists.xs) * self.vars.b))
          else
            self:say((self.vars.s1 .. self.vars.s1))
            if (not (scratch.get("s2") > self.vars.b)) then
              scratch.set("b", (scratch.list_length(self.lists.ys) % self.lists.ys[#self.lists.xs + 1]))
              self.vars.c = (scratch.get("s2") .. scratch.get("s1"))
              scratch.change("a", (-(self.vars.b)))
            elseif (scratch.list_contains(self.lists.xs, scratch.list_length(self.lists.xs)) or (scratch.list_index_of(self.lists.xs, table.concat(self.lists.ys, " ")) == scratch.get("s1"))) then
              self.vars.d = (-(scratch.length(scratch.get("s1"))))
              scratch.change("b", scratch.mathop("floor", self.lists.ys[#self.lists.xs]))
              table.insert(self.lists.ys, 2, (-(self.lists.ys[#self.lists.ys])))
            end
          end
          self.vars.a = ((scratch.list_item(self.lists.xs, #self.lists.xs) + scratch.list_item(self.lists.xs, #self.lists.xs + 1)) - scratch.round(#self.lists.xs))
          self.vars.s1 = (scratch.list_item(self.lists.ys, #self.lists.xs) + scratch.list_index_of(self.lists.xs, self.lists.xs[2]))
          self.vars.d = self.vars.d + scratch.length("10")
          scratch.wait(0)
          self.vars.b = ((scratch.list_index_of(self.lists.xs, scratch.get("s2")) // scratch.list_item(self.lists.ys, -1)) * scratch.random(-3, 10))
        end),
      },
    },
  },
}
