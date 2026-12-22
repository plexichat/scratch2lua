local scratch = require("scratch")

return scratch.project{
  name = "ipairs loop",
  stage = {},
  sprites = {
    {
      name = "Iterator",
      variables = { sum = 0, count = 0, last = 0, local_sum = 0 },
      lists = { items = { 4, 5, 6 } },
      scripts = {
        scratch.when_green_flag(function(self)
          for i, v in ipairs(self.lists.items) do
            self.vars.sum = self.vars.sum + v
            self.vars.count = self.vars.count + 1
            self.vars.last = i
            scratch.yield()
          end
          local nums = { 2, 3, 5 }
          for i, v in ipairs(nums) do
            self.vars.local_sum = self.vars.local_sum + v
            scratch.yield()
          end
        end),
      },
    },
  },
}
