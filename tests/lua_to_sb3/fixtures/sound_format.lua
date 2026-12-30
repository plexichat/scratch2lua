return {
  name = "sound format",
  stage = {
    sounds = {
      { name = "beep", format = "adpcm", rate = 48000, samples = 100 },
      { name = "quiet" },
      "click",
    },
  },
  sprites = {
    {
      name = "Player",
      costumes = { "costume1" },
      sounds = {
        { name = "pop", format = "", rate = 44100, samples = 0 },
      },
      scripts = {
        function(self)
        end,
      },
    },
  },
}
