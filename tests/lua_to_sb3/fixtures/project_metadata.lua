return {
  name = "project metadata",
  extensions = { "music" },
  meta = { semver = "3.0.0", vm = "15.4.0", agent = "Mozilla/5.0 test" },
  stage = {
    video_transparency = 25,
    video_state = "on-flipped",
    text_to_speech_language = "en",
    comment_meta = {
      { text = "Stage workspace comment.", x = 11, y = 22, width = 240, height = 90, minimized = true },
    },
  },
  sprites = {
    {
      name = "Commented",
      variables = { x = 0 },
      comment_meta = {
        { text = "Before the assignment.", x = 12, y = 34, width = 250, height = 80, minimized = true },
      },
      scripts = {
        function(self)
          -- Before the assignment.
          self:pen_clear()
          self.vars.x = 1
        end,
      },
    },
  },
}
-- Stage workspace comment.
