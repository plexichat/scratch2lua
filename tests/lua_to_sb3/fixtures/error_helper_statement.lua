local function join(a, b) return tostring(a) .. tostring(b) end

return {
  name = "error helper statement",
  stage = {},
  sprites = {
    {
      name = "Joiner",
      variables = { x = "" },
      scripts = {
        function(self)
          join(1, 2)
        end,
      },
    },
  },
}
