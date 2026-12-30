return {
  name = "error comment meta unused",
  stage = {},
  sprites = {
    {
      name = "Commented",
      variables = { x = 0 },
      comment_meta = {
        { text = "Not present in the source.", x = 1, y = 2 },
      },
      scripts = {
        function(self)
          self.vars.x = 1
        end,
      },
    },
  },
}
