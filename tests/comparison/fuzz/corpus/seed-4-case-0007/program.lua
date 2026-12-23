local scratch = require("scratch")

return scratch.project{
  name = "fuzz-4-7",
  stage = {},
  sprites = {
    {
      name = "Fuzzer",
      x = 0, y = 0,
      variables = { a = 1.5, b = 0.5, c = 2.25, d = 3.14159, s1 = "", s2 = "10", w1 = 0, w2 = 0 },
      lists = { xs = {  }, ys = { 7, 3.14159, 2 } },
      procedures = {
        bump = {
          proccode = "bump %s",
          params = { { name = "n", type = "number", default = "" } },
          warp = true,
          body = function(self, n)
            self.vars.b = self.vars.b - n
          end,
        },
        countdown = {
          proccode = "countdown %n",
          params = { { name = "n", type = "number", default = "0" } },
          warp = true,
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
          warp = false,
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
          warp = false,
          body = function(self, n)
            for i = 1, n do
              self.vars.b = self.vars.b + i
            end
          end,
        },
      },
      scripts = {
        scratch.when_green_flag(function(self)
          scratch.yield()
          self.lists.xs = {}
          self:say(scratch.letter_of(#self.lists.ys, (scratch.list_contents(self.lists.xs) .. table.concat(self.lists.xs, " "))))
          self:spin(2)
          self:bump((3.14159 % scratch.list_index_of(self.lists.xs, #self.lists.xs)))
          scratch.yield()
          self.vars.w1 = 0
          while self.vars.w1 < 2 do
            self.vars.w1 = self.vars.w1 + 1
            self:bump(scratch.round(2.25))
            scratch.yield()
          end
          self.vars.w1 = 0
          while self.vars.w1 < 4 do
            self.vars.w1 = self.vars.w1 + 1
            self:turn_left((scratch.list_length(self.lists.ys) - self.lists.ys[#self.lists.xs + 1]))
            self.vars.s2 = scratch.letter_of(-1, scratch.join("5", scratch.get("s1")))
            scratch.yield()
          end
          self.vars.d = scratch.length(scratch.letter_of(2, "  "))
          self.vars.w1 = 0
          repeat
            self.vars.w2 = 0
            while self.vars.w2 < 3 do
              self.vars.w2 = self.vars.w2 + 1
              self.vars.s2 = scratch.round(scratch.list_item(self.lists.ys, scratch.random(1, 3)))
              scratch.yield()
            end
            self.vars.d = (scratch.list_contents(self.lists.ys) .. scratch.get("s2"))
            table.remove(self.lists.ys, -1)
            self.vars.w1 = self.vars.w1 + 1
            scratch.yield()
          until self.vars.w1 >= 2
          self:bump(scratch.length(table.concat(self.lists.xs, " ")))
          for _ = 1, 28 do
            table.insert(self.lists.xs, 3)
            scratch.yield()
          end
          self.vars.s2 = (scratch.join(scratch.list_contents(self.lists.xs), self.vars.s2) .. scratch.join(self.vars.s1, scratch.get("s2")))
        end),
        scratch.when_cloned(function(self)
          self.vars.a = self.vars.a + 1
          table.insert(self.lists.ys, "clone")
        end),
      },
    },
  },
}
