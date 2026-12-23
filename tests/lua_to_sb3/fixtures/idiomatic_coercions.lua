-- Bare coercion helpers, base-10 tonumber, math.min/max and small integer
-- powers emitted by the readability pass.
local function calc(self)
  local a = tostring(42)
  local b = to_number("12") + 1
  local c = to_string(7)
  local d = tonumber("5", 10) + 0
  local e = math.min(3, 7)
  local f = math.max(3, 7)
  local x = self.vars.x
  local g = x ^ 2
  self.vars.out = a .. ":" .. b .. ":" .. c .. ":" .. d .. ":" .. e .. ":" .. f .. ":" .. g
end

return {
  name = "idiomatic coercions",
  fps = 30,
  stage = {},
  sprites = {
    {
      name = "Coerce",
      x = 0, y = 0, direction = 90, size = 100,
      visible = true,
      costumes = { "costume1" },
      variables = { x = 4, out = "" },
      lists = {},
      procedures = {
        calc = {
          proccode = "calc",
          params = {},
          warp = true,
          body = calc,
        },
      },
      scripts = {
        function(self)
          self:calc()
        end,
      },
    },
  },
}
