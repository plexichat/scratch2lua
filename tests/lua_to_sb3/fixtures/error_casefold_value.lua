-- A hoisted case-folded local is only valid as a comparison operand.
return {
  name = "error casefold value",
  stage = {},
  sprites = {
    {
      name = "Bad",
      variables = { word = "Alpha", out = "" },
      scripts = {
        function(self)
          local folded = string.lower(tostring(self.vars.word))
          self.vars.out = folded
        end,
      },
    },
  },
}
