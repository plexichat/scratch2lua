return {
  name = "error string sub dynamic",
  stage = {},
  sprites = {
    {
      name = "Slicer",
      variables = { i = -1, out = "" },
      scripts = {
        function(self)
          self.i = -1
          while string.sub("abcde", self.i, self.i) ~= "" do
            self.out = self.out .. "x"
            self.i = self.i + 1
          end
        end,
      },
    },
  },
}
