local function truthy(v) return v ~= 0 and v ~= "" end

return {
  name = "error truthy value",
  stage = {},
  sprites = {
    {
      name = "Truther",
      variables = { x = 0, y = 1 },
      scripts = {
        function(self)
          self.vars.x = truthy(self.vars.y)
        end,
      },
    },
  },
}
