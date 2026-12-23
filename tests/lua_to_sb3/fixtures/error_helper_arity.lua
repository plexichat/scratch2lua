local function join(a, b) return tostring(a) .. tostring(b) end

return {
  name = "error helper arity",
  stage = {},
  sprites = {
    {
      name = "Joiner",
      variables = { x = "" },
      scripts = {
        function(self)
          self.vars.x = join(1)
        end,
      },
    },
  },
}
