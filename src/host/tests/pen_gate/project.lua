-- Pen gate fixture: draws a line in frame 0, then records the host's
-- pen merge tail and draws a stamp plus a line in frame 1.
return {
  name = "pen_gate",
  fps = 30,
  broadcasts = {},
  stage = require("stage"),
  sprites = {
    (require("sprites.Pen")),
  },
}
