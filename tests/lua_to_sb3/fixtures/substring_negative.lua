return {
  name = "substring negative",
  stage = {},
  sprites = {
    {
      name = "Slicer",
      variables = {
        last = "", first = "", neg2 = "", dyn = "", method = "",
        oob = "", zero = "", idx = -1, word = "abcde",
      },
      scripts = {
        function(self)
          self.last = string.sub("abcde", -1, -1)
          self.first = string.sub("abcde", -5, -5)
          self.neg2 = string.sub("abcde", -2, -2)
          self.idx = -3
          self.dyn = string.sub(self.word, self.idx, self.idx)
          self.method = self.word:sub(self.idx, self.idx)
          self.oob = string.sub("abcde", -9, -9)
          self.zero = string.sub("abcde", 0, 0)
          self.dyn = self.dyn .. ":" .. string.sub(self.word, -1, -1)
        end,
      },
    },
  },
}
