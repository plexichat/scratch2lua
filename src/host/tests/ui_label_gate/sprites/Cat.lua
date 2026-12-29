-- Cat: says a long sentence (wraps), hides, then asks a question and waits.
-- Because the asking sprite is hidden, scratch-vm shows the prompt as the
-- ask box label instead of a say bubble. Records the answer and says "Hi " ..
-- answer. Lives increments every frame.
local scratch = require("scratch")

local function when_green_flag(self)
  self.vars.lives = 3
  self:say("Hello there! This is a long sentence that should wrap across several lines in the speech bubble.")
  scratch.yield()
  scratch.yield()
  scratch.yield()
  scratch.yield()
  self:say("")
  scratch.yield()
  scratch.yield()
  scratch.hide()
  scratch.ask_and_wait("What is your name?")
  local reply = scratch.answer()
  scratch.stage.vars.answer = reply
  self:say("Hi " .. reply)
  while true do
    self.vars.lives = self.vars.lives + 1
    scratch.yield()
  end
end

return {
  name = "Cat",
  x = -100, y = 0, direction = 90, size = 100,
  visible = true, draggable = false,
  rotation_style = "all around",
  layer_order = 1,
  current_costume = 0,
  volume = 100,
  costumes = {
    { name = "cat", asset = "Cat/cat.svg", resolution = 1,
      cx = 32, cy = 32, w = 64, h = 64 },
  },
  sounds = {},
  variables = { lives = 3 },
  lists = {},
  procedures = {},
  scripts = {
    scratch.when_green_flag(when_green_flag),
  },
}
