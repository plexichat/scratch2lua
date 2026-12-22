local scratch = require("scratch")

return scratch.project{
  name = "fuzz-20261222-23",
  stage = {},
  sprites = {
    {
      name = "Fuzzer",
      x = 0, y = 0,
      variables = { a = -3, b = 1, c = -1, d = 5, s1 = "1.5", s2 = "false", w1 = 0, w2 = 0 },
      lists = { xs = { "world", "1e2" }, ys = {  } },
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
          if scratch.contains("true", "world") then
            table.remove(self.lists.xs)
            self:bump(scratch.length(scratch.get("s1")))
          elseif (self.vars.s1 ~= scratch.get("s1")) then
            self:change_x((self.lists.ys[#self.lists.ys] / #self.lists.xs))
            self:say(scratch.letter_of(99, scratch.join("Hello", "  ")))
          else
            self:say(scratch.letter_of(1, table.concat(self.lists.ys, " ")))
            if ((" 7 " <= "007") or false) then
              self:set_size((#self.lists.xs + scratch.list_item(self.lists.ys, #self.lists.xs)))
            else
              self.vars.s2 = (self.lists.xs[scratch.random(1, 3)] / scratch.list_index_of(self.lists.xs, scratch.list_contents(self.lists.xs)))
              self.x = (scratch.list_index_of(self.lists.ys, scratch.get("s2")) + self.lists.xs[2])
            end
          end
          self.x = scratch.random(-2.5, 2.5)
          self.vars.w1 = 0
          repeat
            if (#self.lists.xs >= 3) then
              table.insert(self.lists.xs, #self.lists.ys, scratch.round(scratch.list_length(self.lists.xs)))
              self:say(scratch.list_contents(self.lists.xs))
            else
              self:say((scratch.list_contents(self.lists.ys) .. "world"))
              self:say(table.concat(self.lists.ys, " "))
              self:change_y((-(scratch.list_length(self.lists.xs))))
            end
            table.insert(self.lists.ys, table.concat(self.lists.xs, " "))
            table.insert(self.lists.xs, (scratch.list_item(self.lists.xs, 1) + #self.lists.xs))
            self.vars.w1 = self.vars.w1 + 1
            scratch.yield()
          until self.vars.w1 >= 3
          for i1 = 1, 2 do
            self:pen_clear()
            table.remove(self.lists.xs, scratch.random(1, 3))
            table.remove(self.lists.xs)
            scratch.yield()
          end
          table.insert(self.lists.xs, #self.lists.xs + 1, scratch.list_contents(self.lists.ys))
          self.vars.a = ((self.vars.b % #self.lists.xs) % scratch.round(scratch.list_item(self.lists.ys, 0)))
          for _ = 1, 3 do
            self:set_pen_color(0x000000)
            scratch.yield()
          end
          table.remove(self.lists.xs, 1)
          self.vars.a = ((#self.lists.ys * scratch.list_index_of(self.lists.ys, #self.lists.ys)) / scratch.length(table.concat(self.lists.ys, " ")))
          self:bump((#self.lists.ys % self.vars.d))
          self.vars.s1 = ((self.vars.s1 .. table.concat(self.lists.ys, " ")) .. table.concat(self.lists.ys, " "))
        end),
      },
    },
  },
}
