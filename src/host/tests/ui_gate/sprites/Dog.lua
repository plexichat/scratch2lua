-- Dog: thinks "Hmm..." for two frames, then clears the bubble.
local scratch = require("scratch")

local function when_green_flag(self)
  self:think("Hmm...")
  scratch.yield()
  scratch.yield()
  self:think("")
  while true do
    scratch.yield()
  end
end

return {
  name = "Dog",
  x = 100, y = 0, direction = 90, size = 100,
  visible = true, draggable = false,
  rotation_style = "all around",
  layer_order = 2,
  current_costume = 0,
  volume = 100,
  costumes = {
    { name = "dog", asset = "Dog/dog.svg", resolution = 1,
      cx = 32, cy = 32, w = 64, h = 64 },
  },
  sounds = {},
  variables = {},
  lists = {},
  procedures = {},
  scripts = {
    scratch.when_green_flag(when_green_flag),
  },
}
