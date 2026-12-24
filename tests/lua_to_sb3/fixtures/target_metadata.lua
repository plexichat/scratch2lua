local scratch = require("scratch")

return scratch.project{
  name = "target metadata",
  stage = {
    volume = 80,
    tempo = 120,
    costumes = { "backdrop1" },
  },
  sprites = {
    {
      name = "Meta",
      volume = 50,
      draggable = true,
      costumes = {
        { name = "bitmap", resolution = 2, cx = 2, cy = 3, w = 4, h = 5 },
      },
    },
  },
}
