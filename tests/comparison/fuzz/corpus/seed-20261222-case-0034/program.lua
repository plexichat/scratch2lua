local scratch = require("scratch")

return scratch.project{
  name = "fuzz-20261222-34",
  stage = {},
  sprites = {
    {
      name = "Fuzzer",
      x = 0, y = 0,
      variables = { a = -3, b = 3.14159, c = 100, d = 3, s1 = "007", s2 = "Hello", w1 = 0, w2 = 0 },
      lists = { xs = { "Hello" }, ys = {  } },
      procedures = {
        bump = {
          proccode = "bump %s",
          params = { { name = "n", type = "number", default = "" } },
          warp = false,
          body = function(self, n)
            table.insert(self.lists.xs, n)
          end,
        },
      },
      scripts = {
        scratch.when_green_flag(function(self)
          self.vars.b = scratch.length(table.concat(self.lists.ys, " "))
          self:set_pen_size(3)
          self.visible = true
          self.lists.ys = {}
          self.lists.xs = {}
          self.vars.d = scratch.random(0.5, 2.5)
          self.vars.d = (-((scratch.list_index_of(self.lists.xs, 1) // self.lists.xs[scratch.random(1, 3)])))
          self:bump(scratch.mathop("log", self.vars.c))
          self:say((scratch.join(scratch.list_contents(self.lists.xs), table.concat(self.lists.ys, " ")) .. scratch.list_contents(self.lists.ys)))
          scratch.yield()
        end),
      },
    },
  },
}
