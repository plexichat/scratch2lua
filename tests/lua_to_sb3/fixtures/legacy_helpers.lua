local scratch = require("scratch")

return scratch.project{
  name = "legacy helpers",
  stage = {},
  sprites = {
    {
      name = "Legacy",
      variables = { count = 0, item = 0, legacy = 0, spin = 0 },
      lists = { items = { 1, 2, 3 } },
      procedures = {
        add = {
          proccode = "add %s",
          params = { { name = "n", type = "number", default = "" } },
          warp = false,
          body = function(n)
            scratch.change("legacy", n)
          end,
        },
      },
      scripts = {
        scratch.when_green_flag(function()
          scratch.set("count", 0)
          scratch.repeat_(3, function()
            scratch.change("count", 1)
          end)
          scratch.repeat_until(function()
            return scratch.gt(scratch.get("count"), 5)
          end, function()
            scratch.change("count", 1)
          end)
          scratch.while_(function()
            return scratch.lt(scratch.get("count"), 7)
          end, function()
            scratch.change("count", 1)
          end)
          scratch.wait_until(function()
            return scratch.eq(scratch.get("count"), 7)
          end)
          while not scratch.eq(scratch.get("count"), 7) do
            scratch.yield()
          end
          scratch.for_each("i", "items", function()
            scratch.set("item", scratch.add(scratch.get("item"), scratch.list_item("items", scratch.get("i"))))
          end)
          scratch.list_set("items", 1, 9)
          scratch.call("add", 4)
          scratch.forever(function()
            scratch.change("spin", 1)
          end)
        end),
      },
    },
  },
}
