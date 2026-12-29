local scratch = require("scratch")

return scratch.project{
  name = "procedure omitted args",
  stage = {},
  sprites = {
    {
      name = "ProcArgs",
      variables = {
        word1 = "x", num1 = "x", flag1 = -1, flag2 = -1,
        out2 = "", flag3 = -1, out3 = "x", flag4 = -1,
      },
      procedures = {
        greet = {
          proccode = "greet %s %b %s",
          params = {
            { name = "word", type = "string", default = "hello" },
            { name = "loud", type = "boolean", default = false },
            { name = "count", type = "number", default = 5 },
          },
          body = function(self, word, loud, count)
            self.vars.word1 = word
            self.vars.num1 = count
            if loud then
              self.vars.flag1 = 1
            end
          end,
        },
        check_bool = {
          proccode = "check %b",
          params = { { name = "yes", type = "boolean", default = true } },
          body = function(self, yes)
            if yes then
              self.vars.flag2 = 10
            else
              self.vars.flag2 = 20
            end
          end,
        },
        explicit = {
          proccode = "explicit %s %b",
          params = {
            { name = "word", type = "string", default = "hello" },
            { name = "loud", type = "boolean", default = false },
          },
          body = function(self, word, loud)
            self.vars.out3 = word
            if loud then
              self.vars.flag4 = 100
            end
          end,
        },
      },
      scripts = {
        function(self)
          self:greet()
          self:check_bool()
          self:greet("hi", true, 3)
          self.vars.out2 = self.vars.word1
          self.vars.flag3 = self.vars.flag1
          self:explicit(nil, true)
        end,
      },
    },
  },
}
