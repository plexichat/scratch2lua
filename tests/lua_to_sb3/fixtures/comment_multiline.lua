return {
  name = "multiline comments",
  stage = {
    comment_meta = {
      { text = "First line\nSecond line", x = 10, y = 20, width = 210, height = 70, minimized = false },
      { text = "", x = 30, y = 40, width = 180, height = 60, minimized = true },
    },
  },
  sprites = {},
}
--[[First line
Second line]]
--
