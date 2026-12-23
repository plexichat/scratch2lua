-- Idiomatic split project: plain project table, require aliases for values,
-- scripts, procedures and part modules, and stage access through self.stage.
return {
  name = "Idiomatic split",
  fps = 30,
  broadcasts = { "Go" },
  stage = require("stage"),
  sprites = {
    (require("sprites.Runner")),
  },
}
