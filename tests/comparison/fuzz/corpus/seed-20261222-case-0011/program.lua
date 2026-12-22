local scratch = require("scratch")

return scratch.project{
  name = "fuzz-20261222-11",
  stage = {},
  sprites = {
    {
      name = "Fuzzer",
      x = 0, y = 0,
      variables = { a = 0.1, b = 3, c = 7, d = 7, s1 = "x y", s2 = "", w1 = 0, w2 = 0 },
      lists = { xs = { 3, 2.25, " 7 " }, ys = {  } },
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
          scratch.wait(0)
          self:say(table.concat(self.lists.xs, " "))
          self.vars.w1 = 0
          repeat
            scratch.wait(0)
            if (self.vars.s1 < scratch.get("s2")) then
              self.vars.b = ((-(scratch.list_item(self.lists.ys, 1))) % scratch.length(table.concat(self.lists.xs, " ")))
              scratch.change("b", (-(3)))
              table.insert(self.lists.ys, scratch.join(scratch.get("s2"), scratch.list_contents(self.lists.ys)))
            elseif (scratch.list_length(self.lists.xs) < scratch.list_item(self.lists.ys, scratch.random(1, 3))) then
              self.vars.b = (scratch.list_contents(self.lists.xs) .. scratch.get("s2"))
              self:say((scratch.get("s1") .. self.vars.s1))
            else
              table.insert(self.lists.ys, (self.lists.ys[3] / scratch.list_length(self.lists.ys)))
              scratch.yield()
            end
            self.vars.w1 = self.vars.w1 + 1
            scratch.yield()
          until self.vars.w1 >= 2
          self.vars.a = (scratch.get("s2") .. table.concat(self.lists.ys, " "))
          self.lists.ys[2] = scratch.list_contents(self.lists.xs)
          self.vars.w1 = 0
          repeat
            self.vars.w2 = 0
            while self.vars.w2 < 4 do
              self.vars.w2 = self.vars.w2 + 1
              table.insert(self.lists.xs, 99, table.concat(self.lists.ys, " "))
              self.vars.b = self.vars.b + scratch.length(self.vars.s1)
              self.lists.xs[#self.lists.ys] = table.concat(self.lists.ys, " ")
              scratch.yield()
            end
            self.vars.w1 = self.vars.w1 + 1
            scratch.yield()
          until self.vars.w1 >= 4
          for _ = 1, 4 do
            self:say(scratch.join(("5" .. scratch.list_contents(self.lists.xs)), (table.concat(self.lists.xs, " ") .. scratch.get("s2"))))
            self:say(scratch.letter_of(#self.lists.xs, scratch.list_contents(self.lists.ys)))
            self.vars.d = (self.vars.s2 .. scratch.get("s1"))
            scratch.yield()
          end
          scratch.set("c", (-(#self.lists.ys)))
          self.vars.s2 = (-(scratch.list_index_of(self.lists.xs, scratch.list_contents(self.lists.ys))))
          self:set_pen_color(0x00FF00)
        end),
      },
    },
  },
}
